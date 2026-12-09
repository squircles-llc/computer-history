import CoreML
import CoreVideo
import Foundation

/// center x, center y, width, height (in pixels of the 1024 x 576 input), one score for each class, and for a segmenter the mask rows, which are not read.
nonisolated struct RawDetector {
    let model: MLModel
    let inputName: String
    let outputName: String
    let classCount: Int

    init(contentsOf url: URL, classCount: Int, configuration: MLModelConfiguration) throws {
        model = try MLModel(contentsOf: url, configuration: configuration)
        inputName = model.modelDescription.inputDescriptionsByName.first { $0.value.type == .image }!.key
        // The detection output is the one with three dimensions. A segmenter's second output, with four, holds the masks' prototypes.
        outputName = model.modelDescription.outputDescriptionsByName.first { $0.value.multiArrayConstraint?.shape.count == 3 }!.key
        self.classCount = classCount
    }

    /// The model's output for an input image, as it is. Timed apart from the decoding.
    func predict(_ input: CVPixelBuffer) throws -> MLMultiArray {
        let features = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: input)])
        return try model.prediction(from: features).featureValue(for: outputName)!.multiArrayValue!
    }

    /// The boxes whose best class score is above `confidence`, each with that class. Coordinates are in input pixels.
    func candidates(in output: MLMultiArray, confidence: Float) -> [Detection] {
        precondition(output.dataType == .float32 && output.shape.count == 3 && output.shape[1].intValue >= 4 + classCount)
        let places = output.shape[2].intValue
        let rowStride = output.strides[1].intValue, placeStride = output.strides[2].intValue
        var result: [Detection] = []
        output.withUnsafeBufferPointer(ofType: Float.self) { values in
            for place in 0..<places {
                var best: Float = -.infinity
                var bestClass = 0
                for index in 0..<classCount {
                    let score = values[(4 + index) * rowStride + place * placeStride]
                    if score > best { best = score; bestClass = index }
                }
                guard best > confidence else { continue }
                let centerX = values[place * placeStride], centerY = values[rowStride + place * placeStride]
                let width = values[2 * rowStride + place * placeStride], height = values[3 * rowStride + place * placeStride]
                // Ultralytics' xywh2xyxy.
                result.append(Detection(x1: centerX - width / 2, y1: centerY - height / 2, x2: centerX + width / 2, y2: centerY + height / 2, confidence: best, classIndex: bestClass))
            }
        }
        return result
    }
}
