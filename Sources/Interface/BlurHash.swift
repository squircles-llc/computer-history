import CoreGraphics
import Foundation

/// A picture's soft colors as a short string (BlurHash, by Wolt): a few cosine
/// components along each axis, each with a color. The picture is drawn from them at
/// any size, so nothing is stretched.
nonisolated struct BlurHash: Hashable, Sendable {
    private static let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~".utf8)

    let columns: Int
    let rows: Int
    /// The color of each component in linear light, row by row. The first is the average.
    let colors: [SIMD3<Float>]

    init?(_ string: String) {
        var digits: [Int] = []
        for character in string.utf8 {
            guard let digit = Self.alphabet.firstIndex(of: character) else { return nil }
            digits.append(digit)
        }
        guard digits.count >= 6 else { return nil }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 83 + $1 } }
        columns = digits[0] % 9 + 1
        rows = digits[0] / 9 + 1
        guard digits.count == 4 + 2 * columns * rows else { return nil }
        let maximum = Float(digits[1] + 1) / 166
        let average = number(2..<6)
        var colors = [SIMD3<Float>(Self.linear(average >> 16), Self.linear((average >> 8) & 255), Self.linear(average & 255))]
        for index in 1..<columns * rows {
            let value = number(4 + 2 * index..<6 + 2 * index)
            let parts = SIMD3<Float>(Float(value / 361), Float(value / 19 % 19), Float(value % 19))
            let centered = (parts - 9) / 9
            colors.append(centered * centered.replacing(with: -centered, where: centered .< 0) * maximum)
        }
        self.colors = colors
    }

    private static func linear(_ value: Int) -> Float {
        let v = Float(value) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    /// The picture in sRGB at 16 bits a color, so that a slow change of color over a
    /// large picture has no steps.
    func image(width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        func waves(_ count: Int, over length: Int) -> [Float] {
            (0..<length * count).map { cos(Float.pi * Float($0 / count) * Float($0 % count) / Float(length)) }
        }
        let across = waves(columns, over: width), down = waves(rows, over: height)
        var pixels = [UInt16](repeating: .max, count: width * height * 4)
        var line = [SIMD3<Float>](repeating: .zero, count: columns)
        for y in 0..<height {
            // The components of one line, with the vertical waves already in them.
            for i in 0..<columns {
                var sum = SIMD3<Float>.zero
                for j in 0..<rows { sum += colors[i + j * columns] * down[y * rows + j] }
                line[i] = sum
            }
            for x in 0..<width {
                var sum = SIMD3<Float>.zero
                for i in 0..<columns { sum += line[i] * across[x * columns + i] }
                let offset = (y * width + x) * 4
                for channel in 0..<3 {
                    let v = min(1, max(0, sum[channel]))
                    let encoded = v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
                    pixels[offset + channel] = UInt16((encoded * 65535).rounded())
                }
            }
        }
        let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}
