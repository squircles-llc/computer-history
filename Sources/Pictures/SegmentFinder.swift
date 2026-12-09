import CoreML
import Foundation

/// FastSAM-s, a segmenter of everything in an image, used as a finder of boxes: its masks are not read.
nonisolated enum SegmentFinder {
    /// FastSAM's published values for prediction (its inference script and Ultralytics' FastSAM documentation).
    static let confidence: Float = 0.4
    static let overlapThreshold: Float = 0.9
    /// Ultralytics' FastSAM moves a box edge to the image's border when it is nearer than 20 pixels, here as a share of a screen 1440 pixels high.
    static let borderDistance = 20.0 / 1440.0

    /// - Returns: Boxes in screen pixels, the most confident first.
    static func boxes(from output: MLMultiArray, detector: RawDetector, letterbox: Letterbox) -> [Detection] {
        let kept = OverlapRemoval.keep(detector.candidates(in: output, confidence: confidence), threshold: overlapThreshold, byClass: false)
        let width = Float(letterbox.screenWidth), height = Float(letterbox.screenHeight)
        let near = Float(borderDistance) * height
        let whole = Detection(x1: 0, y1: 0, x2: width, y2: height, confidence: 1, classIndex: 0)
        return kept.map { detection in
            var box = letterbox.toScreen(detection)
            if box.x1 < near { box.x1 = 0 }
            if box.y1 < near { box.y1 = 0 }
            if box.x2 > width - near { box.x2 = width }
            if box.y2 > height - near { box.y2 = height }
            // A box that is almost the whole screen becomes the whole screen.
            if Float(box.box.intersectionOverUnion(whole.box)) > 0.9 { box.x1 = 0; box.y1 = 0; box.x2 = width; box.y2 = height }
            return box
        }
    }
}
