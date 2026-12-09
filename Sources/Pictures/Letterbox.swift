import Foundation

/// The rules are Ultralytics' (`LetterBox` and `scale_boxes`).
nonisolated struct Letterbox: Sendable {
    static let inputWidth = 1024
    static let inputHeight = 576
    static let fill: UInt8 = 114

    let screenWidth: Int
    let screenHeight: Int
    let scaledWidth: Int
    let scaledHeight: Int
    let left: Int
    let top: Int

    init(screenWidth: Int, screenHeight: Int) {
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        let ratio = min(Double(Self.inputHeight) / Double(screenHeight), Double(Self.inputWidth) / Double(screenWidth))
        scaledWidth = max(PixelBox.roundedHalfToEven(Double(screenWidth) * ratio), 1)
        scaledHeight = max(PixelBox.roundedHalfToEven(Double(screenHeight) * ratio), 1)
        left = PixelBox.roundedHalfToEven(Double(Self.inputWidth - scaledWidth) / 2 - 0.1)
        top = PixelBox.roundedHalfToEven(Double(Self.inputHeight - scaledHeight) / 2 - 0.1)
    }

    /// The finders' input for a screen: 1024 x 576.
    func input(for screen: PixelImage) -> PixelImage {
        let scaled = Resampling.linear(screen, width: scaledWidth, height: scaledHeight)
        if scaledWidth == Self.inputWidth, scaledHeight == Self.inputHeight { return scaled }
        var bytes = [UInt8](repeating: Self.fill, count: Self.inputWidth * Self.inputHeight * 4)
        for row in 0..<scaledHeight {
            let target = ((row + top) * Self.inputWidth + left) * 4
            bytes.replaceSubrange(target..<(target + scaledWidth * 4), with: scaled.bytes[(row * scaledWidth * 4)..<((row + 1) * scaledWidth * 4)])
        }
        return PixelImage(width: Self.inputWidth, height: Self.inputHeight, bytes: bytes)
    }

    /// Moves a box from the input's pixels to the screen's pixels and cuts it at the screen's edges.
    func toScreen(_ detection: Detection) -> Detection {
        let gainX = Float(scaledWidth) / Float(screenWidth), gainY = Float(scaledHeight) / Float(screenHeight)
        var result = detection
        result.x1 = min(max((detection.x1 - Float(left)) / gainX, 0), Float(screenWidth))
        result.x2 = min(max((detection.x2 - Float(left)) / gainX, 0), Float(screenWidth))
        result.y1 = min(max((detection.y1 - Float(top)) / gainY, 0), Float(screenHeight))
        result.y2 = min(max((detection.y2 - Float(top)) / gainY, 0), Float(screenHeight))
        return result
    }
}
