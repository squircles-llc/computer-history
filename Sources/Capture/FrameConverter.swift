import CoreGraphics
import CoreImage
import CoreVideo

/// Brings images of a display into the encoder's pixel format.
///
/// A screen image arrives in 32 bits a pixel in the colors of its display. The encoder,
/// text recognition and everything else that reads a frame take 4:2:0 bi-planar video
/// range with the Rec. 709 matrix in sRGB, which is also what is stored, so a frame is
/// converted once, here: colors and layout in one pass.
nonisolated final class FrameConverter {
    enum Failure: Error {
        /// The image is not 8 bits a component in 32 bits a pixel, the only layout a screen image comes in.
        case unexpectedImageLayout
        case noPixelBuffer(CVReturn)
    }

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    /// Works in sRGB as encoded, so a color the display and sRGB share comes out with the value it went in with.
    private let context = CIContext(options: [.workingColorSpace: FrameConverter.colorSpace, .cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize = (width: 0, height: 0)

    func pixelBuffer(from image: CGImage) throws -> CVReadOnlyPixelBuffer {
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8 else { throw Failure.unexpectedImageLayout }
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
        context.render(
            CIImage(cgImage: image), to: made, bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height), colorSpace: Self.colorSpace
        )
        // Nothing writes to the buffer from here on.
        nonisolated(unsafe) let finished = made
        return CVReadOnlyPixelBuffer(unsafeBuffer: finished)
    }
}
