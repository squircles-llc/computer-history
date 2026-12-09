import Foundation

/// The removal of overlapping boxes as Ultralytics does it (`non_max_suppression`, which calls torchvision's `nms`).
nonisolated enum OverlapRemoval {
    /// Ultralytics moves the boxes of each class apart by this many pixels, so that only boxes of one class remove each other.
    static let classOffset: Float = 7680
    static let mostCandidates = 30000
    static let mostKept = 1000

    /// - Parameters:
    ///   - candidates: Boxes that passed the confidence threshold, in any order.
    ///   - threshold: A box is removed when it overlaps a kept box of higher confidence by more than this.
    static func keep(_ candidates: [Detection], threshold: Float, byClass: Bool) -> [Detection] {
        // The sort keeps the candidates' order among equal confidences.
        let sorted = candidates.enumerated().sorted { $0.element.confidence != $1.element.confidence ? $0.element.confidence > $1.element.confidence : $0.offset < $1.offset }
            .prefix(mostCandidates).map(\.element)
        let shifted: [Detection] = sorted.map { detection in
            guard byClass else { return detection }
            var moved = detection
            let offset = Float(detection.classIndex) * classOffset
            moved.x1 += offset; moved.y1 += offset; moved.x2 += offset; moved.y2 += offset
            return moved
        }
        var removed = [Bool](repeating: false, count: sorted.count)
        var kept: [Detection] = []
        for index in sorted.indices where !removed[index] {
            kept.append(sorted[index])
            if kept.count == mostKept { break }
            let a = shifted[index]
            let areaA = (a.x2 - a.x1) * (a.y2 - a.y1)
            for other in (index + 1)..<max(index + 1, sorted.count) where !removed[other] {
                let b = shifted[other]
                let width = max(0, min(a.x2, b.x2) - max(a.x1, b.x1)), height = max(0, min(a.y2, b.y2) - max(a.y1, b.y1))
                let overlap = width * height
                if overlap / (areaA + (b.x2 - b.x1) * (b.y2 - b.y1) - overlap) > threshold { removed[other] = true }
            }
        }
        return kept
    }
}
