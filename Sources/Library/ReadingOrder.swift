import CoreGraphics
import Foundation

/// The order in which the lines of a picture are read: column by column, and the rows of a
/// table one after another. Text recognition gives the lines by height across the whole
/// picture, which mixes columns that stand side by side.
///
/// The page is cut again and again at its empty bands, as in the recursive XY cut of Nagy
/// and Seth (1984). Columns are cut apart only where both hold several rows side by side
/// that do not pair up as the rows of a table do.
nonisolated enum ReadingOrder {
    /// - Parameter boxes: In the pixels or points of the picture, with a top-left origin. A
    ///   unit rectangle will not do: gaps across are compared with gaps down.
    /// - Returns: The indices of `boxes` in the order they are read.
    static func order(of boxes: [CGRect], isRightToLeft: Bool = false) -> [Int] {
        // Right to left is the same page seen in a mirror. A line recognized with no height or
        // width takes one pixel: every cut below has a line on each side only when all lines take room.
        let boxes = boxes.map {
            CGRect(x: isRightToLeft ? -$0.maxX : $0.minX, y: $0.minY, width: max(1, $0.width), height: max(1, $0.height))
        }
        return Page(boxes: boxes).order(Array(boxes.indices))
    }

    /// Whether most of the letters are of scripts written from right to left.
    static func isRightToLeft(_ texts: [String]) -> Bool {
        var balance = 0
        for scalar in texts.lazy.flatMap(\.unicodeScalars) where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: balance += 1
            default: balance -= 1
            }
        }
        return balance > 0
    }

    private struct Page {
        let boxes: [CGRect]
        /// The part of one side's rows that must have a partner on the other to be a table.
        private static let tableShare = 0.8

        func order(_ ids: [Int]) -> [Int] {
            guard ids.count > 1 else { return ids }
            let height = ids.map { boxes[$0].height }.sorted()[ids.count / 2]
            let across = Self.widestGap(ids.map { (boxes[$0].minX, boxes[$0].maxX) })
            let down = Self.widestGap(ids.map { (boxes[$0].minY, boxes[$0].maxY) })
            let hasColumnGap = across.map { $0.width >= height } ?? false
            if let across, hasColumnGap {
                let sides = split(ids) { boxes[$0].midX < across.middle }
                if let (band, rest) = rowAcross(ids, both: Set(sides.0), lineHeight: height) { return order(band) + order(rest) }
                if across.width >= down?.width ?? 0, areColumns(sides.0, sides.1, lineHeight: height) { return order(sides.0) + order(sides.1) }
            }
            if let down {
                let bands = split(ids) { boxes[$0].midY < down.middle }
                return order(bands.0) + order(bands.1)
            }
            if let across, hasColumnGap || rowCount(ids) == 1 {
                let sides = split(ids) { boxes[$0].midX < across.middle }
                return order(sides.0) + order(sides.1)
            }
            return byRows(ids, lineHeight: height)
        }

        private func split(_ ids: [Int], _ isFirst: (Int) -> Bool) -> ([Int], [Int]) { (ids.filter(isFirst), ids.filter { !isFirst($0) }) }

        /// The widest stretch that no interval covers. Both sides of it hold some.
        private static func widestGap(_ intervals: [(CGFloat, CGFloat)]) -> (width: CGFloat, middle: CGFloat)? {
            var widest: (width: CGFloat, middle: CGFloat)?
            var end: CGFloat?
            for (from, to) in intervals.sorted(by: { $0.0 < $1.0 }) {
                if let end, from - end > widest?.width ?? 0 { widest = (from - end, (from + end) / 2) }
                end = max(end ?? to, to)
            }
            return widest
        }

        /// One row that stands above both sides, such as a menu bar, is a band of its own. The
        /// first lines of two columns can stand side by side as well, so a row has its lines
        /// at one height and is set off from what follows.
        private func rowAcross(_ ids: [Int], both first: Set<Int>, lineHeight: CGFloat) -> (band: [Int], rest: [Int])? {
            var end: CGFloat?
            for id in ids.sorted(by: { boxes[$0].minY < boxes[$1].minY }) {
                if let end, boxes[id].minY >= end {
                    let (band, rest) = split(ids) { boxes[$0].minY < end }
                    let middles = band.map { boxes[$0].midY }
                    guard boxes[id].minY - end >= lineHeight / 2, middles.max()! - middles.min()! < lineHeight / 4 else { return nil }
                    return rowCount(band) == 1 && Set(band.map(first.contains)).count == 2 ? (band, rest) : nil
                }
                end = max(end ?? boxes[id].maxY, boxes[id].maxY)
            }
            return nil
        }

        private func areColumns(_ first: [Int], _ second: [Int], lineHeight: CGFloat) -> Bool {
            guard let tops = first.map({ boxes[$0].minY }).min(), let otherTops = second.map({ boxes[$0].minY }).min(),
                  let ends = first.map({ boxes[$0].maxY }).max(), let otherEnds = second.map({ boxes[$0].maxY }).max() else { return false }
            let isBeside = { (id: Int) in boxes[id].midY >= max(tops, otherTops) && boxes[id].midY <= min(ends, otherEnds) }
            let first = first.filter(isBeside), second = second.filter(isBeside)
            guard rowCount(first) > 1, rowCount(second) > 1 else { return false }
            func paired(_ ids: [Int], with others: [Int]) -> Double {
                let count = ids.count { id in others.contains { abs(boxes[id].midY - boxes[$0].midY) < 0.4 * lineHeight } }
                return Double(count) / Double(ids.count)
            }
            return min(paired(first, with: second), paired(second, with: first)) < Self.tableShare
        }

        /// How many rows the boxes stand in, by the middle half of each.
        private func rowCount(_ ids: [Int]) -> Int {
            var count = 0
            var end = -CGFloat.infinity
            for id in ids.sorted(by: { boxes[$0].minY + boxes[$0].height / 4 < boxes[$1].minY + boxes[$1].height / 4 })
            where boxes[id].minY + boxes[id].height / 4 >= end {
                count += 1
                end = boxes[id].maxY - boxes[id].height / 4
            }
            return count
        }

        private func byRows(_ ids: [Int], lineHeight: CGFloat) -> [Int] {
            var rows: [[Int]] = []
            for id in ids.sorted(by: { boxes[$0].midY < boxes[$1].midY }) {
                if let first = rows.last?.first, boxes[id].midY - boxes[first].midY <= lineHeight / 2 {
                    rows[rows.count - 1].append(id)
                } else {
                    rows.append([id])
                }
            }
            return rows.flatMap { $0.sorted { boxes[$0].minX < boxes[$1].minX } }
        }
    }
}

nonisolated extension FrameContent {
    /// The recognized text with the lines of each part in the order they are read.
    /// - Parameter size: The picture's, of which the boxes are parts.
    func inReadingOrder(size: CGSize) -> FrameContent {
        func ordered(_ lines: [Line]) -> [Line] {
            let boxes = lines.map {
                CGRect(x: $0.box.minX * size.width, y: $0.box.minY * size.height, width: $0.box.width * size.width, height: $0.box.height * size.height)
            }
            return ReadingOrder.order(of: boxes, isRightToLeft: ReadingOrder.isRightToLeft(lines.map(\.text))).map { lines[$0] }
        }
        return FrameContent(lines: ordered(lines.filter(\.isInFrontWindow)) + ordered(lines.filter { !$0.isInFrontWindow }))
    }
}
