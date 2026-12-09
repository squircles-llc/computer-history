import Foundation

/// Two ways to resize, each the same arithmetic as the library that the models' published code uses.
nonisolated enum Resampling {
    // MARK: For the finders: OpenCV's INTER_LINEAR, as Ultralytics' letterbox calls it

    /// Resizes the whole image with plain two-by-two interpolation (no averaging when the image gets smaller).
    /// The arithmetic is OpenCV's for 8-bit images: weights of 11 bits, and its rounding.
    static func linear(_ source: PixelImage, width: Int, height: Int) -> PixelImage {
        if source.width == width, source.height == height { return source }
        func taps(_ count: Int, _ sourceCount: Int) -> (index: [Int], first: [Int32], second: [Int32]) {
            var index = [Int](repeating: 0, count: count)
            var first = [Int32](repeating: 0, count: count)
            var second = [Int32](repeating: 0, count: count)
            let scale = Double(sourceCount) / Double(count)
            for position in 0..<count {
                var fraction = Float((Double(position) + 0.5) * scale - 0.5)
                var start = Int(fraction.rounded(.down))
                fraction -= Float(start)
                if start < 0 { start = 0; fraction = 0 }
                if start >= sourceCount - 1 { start = sourceCount - 1; fraction = 0 }
                index[position] = start
                first[position] = Int32(((1 - fraction) * 2048).rounded(.toNearestOrEven))
                second[position] = Int32((fraction * 2048).rounded(.toNearestOrEven))
            }
            return (index, first, second)
        }
        let columns = taps(width, source.width)
        let rows = taps(height, source.height)
        var result = [UInt8](repeating: 255, count: width * height * 4)
        var upper = [Int32](repeating: 0, count: width * 3)
        var lower = [Int32](repeating: 0, count: width * 3)
        source.bytes.withUnsafeBufferPointer { bytes in
            func fill(_ line: inout [Int32], row: Int) {
                let base = bytes.baseAddress! + row * source.width * 4
                for column in 0..<width {
                    let left = base + columns.index[column] * 4
                    let right = base + min(columns.index[column] + 1, source.width - 1) * 4
                    for channel in 0..<3 {
                        line[column * 3 + channel] = Int32(left[channel]) * columns.first[column] + Int32(right[channel]) * columns.second[column]
                    }
                }
            }
            for row in 0..<height {
                fill(&upper, row: rows.index[row])
                fill(&lower, row: min(rows.index[row] + 1, source.height - 1))
                let first = rows.first[row], second = rows.second[row]
                for column in 0..<width {
                    for channel in 0..<3 {
                        let value = (((first * (upper[column * 3 + channel] >> 4)) >> 16) + ((second * (lower[column * 3 + channel] >> 4)) >> 16) + 2) >> 2
                        result[(row * width + column) * 4 + channel] = UInt8(max(0, min(255, value)))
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
}
