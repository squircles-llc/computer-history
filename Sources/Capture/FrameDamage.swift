import CoreGraphics
import CoreVideo
import Foundation

/// What changed between two frames of one display, for reading only what is new: damage
/// tracking as in remote display, where only the dirty rectangles are sent (RFB, RFC 6143),
/// and a region that moved is sent as a move, not as new pixels (RFB's CopyRect).
///
/// - The frames are compared in square cells of `cell` pixels. A cell has changed when a
///   sample it touches, in any plane, differs by more than the tolerance (`PixelChanges`).
/// - One move up or down is looked for in the largest connected group of changed cells: a
///   scrolled view. It is found by block matching, as motion estimation in video coding
///   finds a block's move: the sum of absolute differences between the rows' brightness
///   profiles, at every vertical offset. Cells that show what the earlier frame showed that
///   far away have moved, not changed.
/// - A line of the earlier reading is the same in place when the pixels of its box and a few
///   around it are, moved when they are the same at the move, and lost otherwise.
///
/// Pure functions of pixels; nothing here reads text.
nonisolated struct FrameDamage {
    /// The side of a cell, in pixels. A cell is the grain of damage: what changed is known
    /// to within a cell, and a cell is small next to a line of text.
    static let cell = 32
    /// How far around a line's box, in pixels, its pixels must be the same for it to be kept:
    /// a character's edge drawn a pixel or two outside the box Vision gives.
    static let linePadding = 4.0
    /// The fewest changed cells, and the least height in pixels, of a group a move is looked
    /// for in: a move of a smaller area saves less than looking for it costs.
    static let moveMinimumCells = 24
    static let moveMinimumHeight = 96

    /// What became of a line of the earlier frame.
    enum Fate: Equatable, Sendable {
        /// Its pixels are the same where it was.
        case inPlace
        /// Its pixels are the same moved by `shift` rows: it now stands that many rows higher.
        case moved
        /// Its pixels changed: it is read again.
        case lost
    }

    let pixelWidth: Int
    let pixelHeight: Int
    /// How far the content of the moved area went up, in rows: what the new frame shows at
    /// row `y` the earlier frame showed at `y + shift`. 0 when nothing moved.
    let shift: Int
    /// Where pixels changed that the move does not explain, in pixels with a top-left origin: for
    /// each changed cell, the box of its pixels that changed. A change is known to the pixel, so
    /// that what is read again around it holds no more of what stayed the same than it must.
    let changes: [CGRect]
    /// What became of each line given, in the order given.
    let fates: [Fate]

    /// The damage between two frames of one size and pixel format, and what became of the
    /// lines of the earlier one, whose boxes are given in pixels with a top-left origin.
    /// `nil` when the frames cannot be compared: another size or format, or pixels that
    /// cannot be looked at.
    init?(from old: CVPixelBuffer, to new: CVPixelBuffer, lines: [CGRect], tolerance: UInt8) {
        let width = CVPixelBufferGetWidth(new), height = CVPixelBufferGetHeight(new)
        guard CVPixelBufferGetPixelFormatType(old) == CVPixelBufferGetPixelFormatType(new),
              CVPixelBufferGetWidth(old) == width, CVPixelBufferGetHeight(old) == height,
              CVPixelBufferLockBaseAddress(old, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(old, .readOnly) }
        guard CVPixelBufferLockBaseAddress(new, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(new, .readOnly) }
        guard let oldPlanes = PixelPlane.planes(of: old), let newPlanes = PixelPlane.planes(of: new) else { return nil }
        let planes = Planes(old: oldPlanes, new: newPlanes, width: width, height: height, tolerance: tolerance)
        let grid = Grid(width: width, height: height)
        let changed = planes.changedCells(in: grid)

        var moved = [Bool](repeating: false, count: changed.count)
        var shift = 0
        let groups = grid.groups(of: changed).sorted { $0.count > $1.count }
        if let group = groups.first, group.count >= Self.moveMinimumCells {
            let area = grid.box(of: group)
            if area.height >= Double(Self.moveMinimumHeight) {
                var best: (count: Int, shift: Int, cells: [Int]) = (0, 0, [])
                for candidate in planes.candidateShifts(in: area) {
                    // What moved came from inside the area.
                    let cells = group.filter { index in
                        let rect = grid.rect(of: index)
                        return rect.minY + Double(candidate) >= area.minY && rect.maxY + Double(candidate) <= area.maxY
                            && planes.isSame(rect, shiftedBy: candidate)
                    }
                    if cells.count > best.count { best = (cells.count, candidate, cells) }
                }
                // A move is taken when it explains a good part of the group.
                if best.count * 4 >= group.count {
                    shift = best.shift
                    for index in best.cells { moved[index] = true }
                }
            }
        }
        let damaged = zip(changed, moved).map { $0 && !$1 }
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        var fates: [Fate] = lines.map { box in
            let padded = box.insetBy(dx: -Self.linePadding, dy: -Self.linePadding).intersection(frame)
            let there = padded.offsetBy(dx: 0, dy: Double(-shift))
            let isMoved = shift != 0 && frame.contains(there) && planes.isSame(there, shiftedBy: shift)
            // A line found both in place and moved is one of lines that look alike: which of
            // them stands where is not known from the pixels.
            if planes.isSame(padded, shiftedBy: 0) { return isMoved ? .lost : .inPlace }
            return isMoved ? .moved : .lost
        }
        // Two lines that would stand in one place are not both there.
        let places = zip(lines, fates).map { box, fate in fate == .moved ? box.offsetBy(dx: 0, dy: Double(-shift)) : box }
        for first in places.indices where fates[first] != .lost {
            for other in places.indices where other > first && fates[other] != .lost && places[first].intersects(places[other]) {
                let shared = places[first].intersection(places[other])
                if shared.width * shared.height * 2 > min(places[first].width * places[first].height, places[other].width * places[other].height) {
                    fates[first] = .lost
                    fates[other] = .lost
                }
            }
        }
        self.fates = fates
        pixelWidth = width
        pixelHeight = height
        self.shift = shift
        changes = damaged.indices.filter { damaged[$0] }.compactMap { planes.changedBox(in: grid.rect(of: $0)) }
    }

    /// The cells of a frame.
    private struct Grid {
        let width: Int, height: Int, columns: Int, rows: Int
        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            columns = (width + FrameDamage.cell - 1) / FrameDamage.cell
            rows = (height + FrameDamage.cell - 1) / FrameDamage.cell
        }

        func rect(of index: Int) -> CGRect {
            let x = index % columns * FrameDamage.cell, y = index / columns * FrameDamage.cell
            return CGRect(x: x, y: y, width: min(FrameDamage.cell, width - x), height: min(FrameDamage.cell, height - y))
        }

        func box(of group: [Int]) -> CGRect {
            group.dropFirst().reduce(rect(of: group[0])) { $0.union(rect(of: $1)) }
        }

        /// The connected groups of set cells, of the eight neighbours.
        func groups(of cells: [Bool]) -> [[Int]] {
            var seen = [Bool](repeating: false, count: cells.count), groups: [[Int]] = []
            for start in cells.indices where cells[start] && !seen[start] {
                var group: [Int] = [], stack = [start]
                seen[start] = true
                while let index = stack.popLast() {
                    group.append(index)
                    let x = index % columns, y = index / columns
                    for neighbourY in max(0, y - 1)...min(rows - 1, y + 1) {
                        for neighbourX in max(0, x - 1)...min(columns - 1, x + 1) {
                            let neighbour = neighbourY * columns + neighbourX
                            if cells[neighbour] && !seen[neighbour] {
                                seen[neighbour] = true
                                stack.append(neighbour)
                            }
                        }
                    }
                }
                groups.append(group)
            }
            return groups
        }
    }

    /// The planes of two frames, compared.
    private struct Planes {
        let old: [PixelPlane], new: [PixelPlane]
        let width: Int, height: Int
        let tolerance: UInt8

        /// Whether `count` bytes are the same within the tolerance.
        private func same(_ a: UnsafeRawPointer, _ b: UnsafeRawPointer, count: Int) -> Bool {
            count <= 0 || memcmp(a, b, count) == 0 || (tolerance > 0 && !PixelChanges.differs(a, b, count: count, tolerance: tolerance))
        }

        /// The samples of a plane that a rectangle of pixels touches: columns as bytes, and rows.
        private func samples(of rect: CGRect, in plane: PixelPlane) -> (start: Int, count: Int, rows: Range<Int>) {
            let left = max(0, Int((rect.minX / Double(plane.across)).rounded(.down)))
            let right = min(plane.width, Int((rect.maxX / Double(plane.across)).rounded(.up)))
            let top = max(0, Int((rect.minY / Double(plane.down)).rounded(.down)))
            let bottom = min(plane.height, Int((rect.maxY / Double(plane.down)).rounded(.up)))
            return (left * plane.bytesPerSample, max(0, right - left) * plane.bytesPerSample, top..<max(top, bottom))
        }

        /// For each cell, whether a sample it touches changed. Each row of a plane is compared
        /// whole first: most rows of a frame are the same.
        func changedCells(in grid: Grid) -> [Bool] {
            var changed = [Bool](repeating: false, count: grid.columns * grid.rows)
            for (oldPlane, newPlane) in zip(old, new) {
                let columns = (0..<grid.columns).map { samples(of: grid.rect(of: $0), in: newPlane) }
                let rowBytes = newPlane.width * newPlane.bytesPerSample
                for row in 0..<newPlane.height {
                    let a = oldPlane.row(row, from: 0), b = newPlane.row(row, from: 0)
                    guard memcmp(a, b, rowBytes) != 0 else { continue }
                    // A row of samples stands for `rows` rows of pixels (two for color in 4:2:0), the
                    // last clipped to the frame.
                    let rows = newPlane.down
                    let first = row * rows / FrameDamage.cell * grid.columns
                    let last = (min(height, (row + 1) * rows) - 1) / FrameDamage.cell * grid.columns
                    for (column, bytes) in columns.enumerated()
                    where stride(from: first, through: last, by: grid.columns).contains(where: { !changed[$0 + column] }) {
                        if !same(a + bytes.start, b + bytes.start, count: bytes.count) {
                            // A sample shared by two rows of cells, as color is in 4:2:0, changes both.
                            for cellRow in stride(from: first, through: last, by: grid.columns) { changed[cellRow + column] = true }
                        }
                    }
                }
            }
            return changed
        }

        /// The box of the pixels of `rect` that differ by more than the tolerance in any plane, on
        /// whole samples of each plane; `nil` when none does.
        func changedBox(in rect: CGRect) -> CGRect? {
            var box: CGRect?
            for (oldPlane, newPlane) in zip(old, new) {
                let bytes = samples(of: rect, in: newPlane)
                let across = Double(newPlane.across), down = Double(newPlane.down)
                for row in bytes.rows {
                    let a = oldPlane.row(row, from: bytes.start), b = newPlane.row(row, from: bytes.start)
                    guard !same(a, b, count: bytes.count) else { continue }
                    let oldBytes = a.assumingMemoryBound(to: UInt8.self), newBytes = b.assumingMemoryBound(to: UInt8.self)
                    let differs = { (index: Int) in abs(Int(oldBytes[index]) - Int(newBytes[index])) > Int(tolerance) }
                    guard let first = (0..<bytes.count).first(where: differs), let last = (0..<bytes.count).last(where: differs) else { continue }
                    let left = Double(bytes.start / newPlane.bytesPerSample + first / newPlane.bytesPerSample) * across
                    let right = Double(bytes.start / newPlane.bytesPerSample + last / newPlane.bytesPerSample + 1) * across
                    let changed = CGRect(x: left, y: Double(row) * down, width: right - left, height: down)
                    box = box.map { $0.union(changed) } ?? changed
                }
            }
            return box?.intersection(rect)
        }

        /// Whether the pixels of `rect` in the new frame are those `shift` rows lower in the
        /// old one, in every plane. A shift that is not a whole number of a plane's rows is
        /// not the same.
        func isSame(_ rect: CGRect, shiftedBy shift: Int) -> Bool {
            guard !rect.isEmpty else { return true }
            for (oldPlane, newPlane) in zip(old, new) {
                guard shift % newPlane.down == 0 else { return false }
                let planeShift = shift / newPlane.down
                let bytes = samples(of: rect, in: newPlane)
                guard bytes.rows.lowerBound + planeShift >= 0, bytes.rows.upperBound + planeShift <= oldPlane.height else { return false }
                for row in bytes.rows where !same(oldPlane.row(row + planeShift, from: bytes.start), newPlane.row(row, from: bytes.start), count: bytes.count) {
                    return false
                }
            }
            return true
        }

        /// The few vertical moves that best match the rows of `area` between the frames, in
        /// rows of the frame, whole rows of every plane: the sums of absolute differences of
        /// the rows' profiles, a sum of brightness over a few short strips across the area.
        func candidateShifts(in area: CGRect) -> [Int] {
            // The first plane is the frame's own size: the luma of 4:2:0, or BGRA, whose
            // green is the most of brightness.
            let oldPlane = old[0], newPlane = new[0]
            let offset = newPlane.bytesPerSample == 4 ? 1 : 0
            let x0 = Int(area.minX), x1 = Int(area.maxX), y0 = Int(area.minY), y1 = Int(area.maxY)
            let rows = y1 - y0, strips = 12, stripWidth = min(8, max(1, (x1 - x0) / strips))
            func profile(_ plane: PixelPlane) -> [Int32] {
                var out = [Int32](repeating: 0, count: rows * strips)
                for y in 0..<rows {
                    let row = plane.row(y0 + y, from: 0).assumingMemoryBound(to: UInt8.self)
                    for strip in 0..<strips {
                        let x = x0 + (x1 - x0 - stripWidth) * strip / max(1, strips - 1)
                        var sum: Int32 = 0
                        for k in 0..<stripWidth { sum += Int32(row[(x + k) * plane.bytesPerSample + offset]) }
                        out[y * strips + strip] = sum
                    }
                }
                return out
            }
            let a = profile(oldPlane), b = profile(newPlane)
            // A move must be whole rows of every plane: two for 4:2:0.
            let step = old.map(\.down).max() ?? 1
            let minimumOverlap = max(48, rows / 8)
            var scores: [(score: Double, shift: Int)] = []
            for shift in stride(from: -(rows - minimumOverlap) / step * step, through: rows - minimumOverlap, by: step) where shift != 0 {
                // New row y against old row y + shift, every fourth row.
                let from = max(0, -shift), to = min(rows, rows - shift)
                var sum: Int64 = 0
                for y in stride(from: from, to: to, by: 4) {
                    let p = y * strips, q = (y + shift) * strips
                    for strip in 0..<strips { sum += Int64(abs(b[p + strip] - a[q + strip])) }
                }
                scores.append((Double(sum) / Double((to - from + 3) / 4), shift))
            }
            // The best few, each at least 4 rows from those before it: next to a good move, moves score well too.
            var picked: [Int] = []
            for (_, shift) in scores.sorted(by: { $0.score < $1.score }) where !picked.contains(where: { abs($0 - shift) < 4 }) {
                picked.append(shift)
                if picked.count == 5 { break }
            }
            return picked
        }
    }
}
