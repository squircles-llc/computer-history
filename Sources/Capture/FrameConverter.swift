import CoreGraphics
import CoreImage
import CoreVideo

/// Brings images of a display into the encoder's pixel format.
///
/// The pixels of a screen image are 32 bits each in the colors of its display. The encoder,
/// text recognition and everything else that reads a frame take 4:2:0 bi-planar video
/// range with the Rec. 709 matrix in sRGB, which is also what is stored, so a frame is
/// converted once, here: colors and layout in one pass.
nonisolated final class FrameConverter {
    enum Failure: Error {
        case noPixelBuffer(CVReturn)
    }

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    /// Works in sRGB as encoded, so a color the display and sRGB share comes out with the value it went in with.
    private let context = CIContext(options: [.workingColorSpace: FrameConverter.colorSpace, .cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize = (width: 0, height: 0)

    func pixelBuffer(from image: KeptImage) throws -> CVReadOnlyPixelBuffer {
        if pool == nil || poolSize != (image.width, image.height) {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: image.width, kCVPixelBufferHeightKey: image.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolSize = (image.width, image.height)
        }
        var made: CVPixelBuffer?
        let status = pool.map { CVPixelBufferPoolCreatePixelBuffer(nil, $0, &made) } ?? kCVReturnAllocationFailed
        guard status == kCVReturnSuccess, let made else { throw Failure.noPixelBuffer(status) }
        // What the numbers in the buffer mean: for the conversion, which takes the matrix
        // from here, and for whoever reads or encodes the buffer afterwards.
        let meaning: [CFString: Any] = [
            kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        CVBufferSetAttachments(made, meaning as CFDictionary, .shouldPropagate)
        // The source is the kept image's own surface, which is the same for every frame of a
        // display: Core Image maps a surface it is given as a source once and keeps it mapped.
        // Its fourth byte is not alpha in every screen image, so the pixels are made opaque.
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var options: [CIImageOption: Any] = [:]
        if let colorSpace = image.colorSpace { options[.colorSpace] = colorSpace }
        let source = CIImage(cvPixelBuffer: image.pixelBuffer, options: options).settingAlphaOne(in: bounds)
        let destination = CIRenderDestination(pixelBuffer: made)
        destination.colorSpace = Self.colorSpace
        // The kept image is written again for the next frame, so the render must have read it before this returns.
        _ = try context.startTask(toRender: source, from: bounds, to: destination, at: .zero).waitUntilCompleted()
        // Nothing writes to the buffer from here on.
        nonisolated(unsafe) let finished = made
        return CVReadOnlyPixelBuffer(unsafeBuffer: finished)
    }
}
