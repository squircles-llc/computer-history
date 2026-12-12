import CoreGraphics
import CoreVideo

/// A plane of a pixel buffer whose samples are whole bytes, for whoever compares the pixels
/// of frames byte by byte. It is good while the buffer's base address is locked.
nonisolated struct PixelPlane {
    let base: UnsafeRawPointer
    let bytesPerRow: Int
    /// How many samples a row holds, and how many rows there are.
    let width: Int
    let height: Int
    let bytesPerSample: Int
    /// How many pixels a sample stands for across and down: 1 for BGRA and luma, 2 for the
    /// color of 4:2:0, whose last sample of a frame of odd size stands for the one pixel left.
    let across: Int
    let down: Int

    /// The planes of a buffer whose base address is locked: the one of 32-bit BGRA, the two
    /// of bi-planar 4:2:0. `nil` for another format, or when the buffer gives no address.
    static func planes(of buffer: CVPixelBuffer) -> [PixelPlane]? {
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
            return [PixelPlane(
                base: base, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer), bytesPerSample: 4, across: 1, down: 1
            )]
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard CVPixelBufferGetPlaneCount(buffer) == 2 else { return nil }
            var planes: [PixelPlane] = []
            // A sample of the second plane is the two chroma bytes of four pixels.
            for (index, bytesPerSample) in [1, 2].enumerated() {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, index) else { return nil }
                let width = CVPixelBufferGetWidthOfPlane(buffer, index), height = CVPixelBufferGetHeightOfPlane(buffer, index)
                guard width > 0, height > 0 else { return nil }
                planes.append(PixelPlane(
                    base: base, bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, index), width: width, height: height,
                    bytesPerSample: bytesPerSample,
                    across: (CVPixelBufferGetWidth(buffer) + width - 1) / width, down: (CVPixelBufferGetHeight(buffer) + height - 1) / height
                ))
            }
            return planes
        default:
            return nil
        }
    }

    /// The bytes of a region, a unit rectangle with a top-left origin: the rows of samples it
    /// touches, where a row's bytes of it start and how many they are. The region is rounded
    /// outwards to whole samples, then widened by `margin` samples on each side, within the
    /// plane.
    func bytes(of region: CGRect, margin: Int = 0) -> (rows: Range<Int>, start: Int, count: Int) {
        let left = max(0, Int((region.minX * Double(width)).rounded(.down)) - margin)
        let right = min(width, Int((region.maxX * Double(width)).rounded(.up)) + margin)
        let top = max(0, Int((region.minY * Double(height)).rounded(.down)) - margin)
        let bottom = min(height, Int((region.maxY * Double(height)).rounded(.up)) + margin)
        return (top..<max(top, bottom), left * bytesPerSample, max(0, right - left) * bytesPerSample)
    }

    /// The first of a row's bytes at `start`.
    func row(_ index: Int, from start: Int) -> UnsafeRawPointer {
        base + index * bytesPerRow + start
    }
}
