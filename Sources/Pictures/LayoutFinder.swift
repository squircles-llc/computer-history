import CoreML
import Foundation

/// YOLO26-s trained on DocLayNet, a detector of the parts of a page. Only the class "Picture" is kept.
nonisolated enum LayoutFinder {
    static let classNames = ["Caption", "Footnote", "Formula", "List-item", "Page-footer", "Page-header", "Picture", "Section-header", "Table", "Text", "Title"]
    static let pictureClass = 6
    /// Ultralytics' value when prediction is not given one.
    static let confidence: Float = 0.25
    /// Ultralytics' value when prediction is not given one.
    static let overlapThreshold: Float = 0.5

    /// - Returns: The boxes of pictures in screen pixels, the most confident first.
    static func boxes(from output: MLMultiArray, detector: RawDetector, letterbox: Letterbox) -> [Detection] {
        OverlapRemoval.keep(detector.candidates(in: output, confidence: confidence), threshold: overlapThreshold, byClass: true)
            .filter { $0.classIndex == pictureClass }
            .map(letterbox.toScreen)
    }
}
