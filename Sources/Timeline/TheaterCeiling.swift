import Accelerate
import AppKit

/// Diffuse light from a flat luminous rectangle onto a perpendicular matte
/// ceiling. Distances in the room are measured in screen heights.
final class TheaterCeiling {
    let layer = CALayer()
    private let overlay = CALayer()
    private var grid: Grid?
    private var screen = CGRect.zero
    private var bounds = CGRect.zero
    private var before: CGImage?
    private var after: CGImage?
    private var transport: Transport?
    private var pending: Task<Void, Never>?
    private static let executor = QueueTaskExecutor(label: "Timeline.TheaterCeiling")

    /// A ceiling point at depth z from the wall projects to a distance
    /// C z / (D − z) above the joint, with lateral scale D / (D − z).
    nonisolated struct Grid: Equatable {
        static let clearance = 0.01
        static let distance = 1.5
        static let width = 160
        static let depthSamples = 320
        let columns: Int
        let step: Double
        let rows: Int

        init(screen: CGRect, bounds: CGRect) {
            // Overscan keeps the ceiling in sight when the whole room is
            // scaled down during the switch back to the full-size picture.
            let width = max(2.5 * screen.width, 1.5 * bounds.width)
            columns = max(2, 2 * Int((0.5 * Double(Self.width) * screen.width / width).rounded()))
            // Ignore layout roundoff. Even at 8K this moves a screen
            // edge by less than a tenth of a pixel.
            let aspect = (screen.width / screen.height * 32768).rounded() / 32768
            step = aspect / CGFloat(columns)
            let joint = screen.maxY + screen.height * Self.clearance
            let fraction = max(0, bounds.maxY - joint) / (bounds.height / 2)
            let depth = Self.distance * min(0.96, max(0.25, 1.15 * fraction))
            rows = Int(ceil(depth * Double(Self.depthSamples)))
        }
    }

    init() {
        layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        layer.addSublayer(overlay)
    }

    deinit { pending?.cancel() }

    func layout(screen: CGRect, bounds: CGRect) {
        self.screen = screen
        self.bounds = bounds
        let next = Grid(screen: screen, bounds: bounds)
        if grid != next {
            grid = next
            update()
        }
        // Keep each field on its own grid until its replacement arrives.
        if transport?.grid == next { place(next) }
    }

    private func place(_ grid: Grid) {
        let joint = screen.maxY + Grid.clearance * screen.height
        let height = joint - bounds.midY
        let step = height / (Grid.distance * Double(Grid.depthSamples))
        layer.bounds = CGRect(x: 0, y: 0, width: Double(Grid.width) * grid.step * screen.height,
                              height: Double(grid.rows) * step)
        // The center of the first sample lies on the dark wall joint.
        layer.position = CGPoint(x: screen.midX, y: joint - step / 2)
        var projection = CATransform3DIdentity
        projection.m24 = -1 / height
        layer.transform = projection
        overlay.frame = layer.bounds
    }

    /// A pause blends its two diffuse fields in the compositor. Playhead
    /// movement alone never samples the pictures or filters them again.
    func show(_ first: CGImage?, blending second: CGImage?, mix: Float, dimming: Float) {
        overlay.opacity = mix
        layer.opacity = 1 - dimming
        guard before !== first || after !== second else { return }
        before = first
        after = second
        update()
    }

    private func update() {
        pending?.cancel()
        if before == nil { layer.contents = nil }
        if after == nil { overlay.contents = nil }
        guard let grid, before != nil || after != nil else { return }
        pending = Task { [weak self, before, after, transport] in
            let images = await Self.render(grid: grid, cached: transport, before: before, after: after)
            guard let self, !Task.isCancelled, let images else { return }
            self.transport = images.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.place(grid)
            self.layer.contents = images.1
            self.overlay.contents = images.2
            CATransaction.commit()
        }
    }

    func settled() async { await pending?.value }

    @concurrent private static func render(
        grid: Grid, cached: Transport?, before: CGImage?, after: CGImage?
    ) async -> (Transport, CGImage?, CGImage?)? {
        await withTaskExecutorPreference(executor) {
            guard !Task.isCancelled else { return nil }
            let transport = if let cached, cached.grid == grid { cached } else { Transport(grid: grid) }
            guard !Task.isCancelled else { return nil }
            let first = before.flatMap(transport.image)
            guard !Task.isCancelled else { return nil }
            return (transport, first, before === after ? first : after.flatMap(transport.image))
        }
    }

    /// The view factor of each patch depends on horizontal displacement,
    /// never on absolute x. Each row of the field is a convolution, with one
    /// fixed kernel per strip of the source. Reuse these for every picture.
    nonisolated struct Transport {
        let grid: Grid
        private let weights: [Float]
        private static let radiance = 0.07
        private static let bands = [0, 1, 2, 4, 8, 16, 32, 64]
        private static let height = 64

        /// The two cosines in the area form of the light transport equation
        /// are z/r at the screen and q/r at the receiver (PBRT, 4e, §13.1).
        /// Integrate z q / (π r⁴) over the patch. q is depth below the ceiling.
        static func viewFactor(z: Double, left: Double, right: Double, top: Double, bottom: Double) -> Double {
            func edge(_ q: Double) -> Double {
                let d = sqrt(z * z + q * q)
                return z / d * (atan2(right, d) - atan2(left, d))
            }
            return (edge(top) - edge(bottom)) / (2 * .pi)
        }

        init(grid: Grid) {
            self.grid = grid
            let count = Grid.width + grid.columns - 1
            let center = count / 2
            var weights = [Float](repeating: 0, count: grid.rows * (Self.bands.count - 1) * count)
            for row in 0..<grid.rows {
                if Task.isCancelled { break }
                let z = Double(row) / Double(Grid.depthSamples)
                for band in 0..<(Self.bands.count - 1) {
                    let a = Grid.clearance + Double(Self.bands[band]) / Double(Self.height)
                    let b = Grid.clearance + Double(Self.bands[band + 1]) / Double(Self.height)
                    let index = (row * (Self.bands.count - 1) + band) * count + center
                    for offset in 0...center {
                        let x = Double(offset) * grid.step
                        let factor = Self.viewFactor(z: z, left: x - grid.step / 2, right: x + grid.step / 2, top: a, bottom: b)
                        weights[index + offset] = Float(factor * Self.radiance)
                        weights[index - offset] = weights[index + offset]
                    }
                }
            }
            self.weights = weights
        }

        /// One sample inside each stratum (PBRT, 4e, §8.5). A regular
        /// downscale can pick every other line of a fine pattern. Keep the
        /// same jitter across frames so that a stationary pattern stays still.
        /// For other pixel formats let Core Graphics convert the source directly.
        private func samples(of image: CGImage, width: Int, height: Int) -> CGImage {
            let w = image.width, h = image.height, stride = image.bytesPerRow
            guard image.bitsPerPixel == 32, image.bitsPerComponent == 8,
                  let space = image.colorSpace, space.model == .rgb,
                  image.alphaInfo != .first, image.alphaInfo != .last,
                  let data = image.dataProvider?.data, CFDataGetLength(data) >= (h - 1) * stride + w * 4,
                  let base = CFDataGetBytePtr(data),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: space, bitmapInfo: image.bitmapInfo.rawValue),
                  let samples = context.data?.assumingMemoryBound(to: UInt32.self) else { return image }
            // Upper 16 bits of the Numerical Recipes linear congruential generator.
            var state: UInt32 = 0
            func jitter(_ index: Int, count: Int, size: Int) -> Int {
                state = state &* 1664525 &+ 1013904223
                return ((index << 16) + Int(state >> 16)) * size / (count << 16)
            }
            withExtendedLifetime(data) {
                let bytes = UnsafeRawPointer(base)
                for row in 0..<height {
                    if Task.isCancelled { return }
                    for column in 0..<width {
                        let x = jitter(column, count: width, size: w)
                        let y = jitter(row, count: height, size: h)
                        samples[row * width + column] = bytes.loadUnaligned(fromByteOffset: y * stride + x * 4, as: UInt32.self)
                    }
                }
            }
            return context.makeImage() ?? image
        }

        /// Convert to linear light before taking the mean of each patch.
        private func sample(_ image: CGImage) -> [Float]? {
            let width = grid.columns
            let height = Self.height
            let samples = samples(of: image, width: width * 4, height: height * 4)
            guard !Task.isCancelled else { return nil }
            var data = [Float](repeating: 0, count: width * height * 4)
            return data.withUnsafeMutableBytes { bytes in
                let format = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 32, bytesPerRow: width * 16,
                                              space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, bitmapInfo: format) else { return nil }
                context.interpolationQuality = .medium
                context.draw(samples, in: CGRect(x: 0, y: 0, width: width, height: height))
                var strips = [Float](repeating: 0, count: (Self.bands.count - 1) * 3 * width)
                let pixels = bytes.bindMemory(to: Float.self)
                for band in 0..<(Self.bands.count - 1) {
                    let range = Self.bands[band]..<Self.bands[band + 1]
                    for row in range {
                        for column in 0..<width {
                            for channel in 0..<3 {
                                strips[(3 * band + channel) * width + column] += pixels[(row * width + column) * 4 + channel] / Float(range.count)
                            }
                        }
                    }
                }
                return strips
            }
        }

        func image(_ source: CGImage) -> CGImage? {
            guard let strips = sample(source) else { return nil }
            let width = Grid.width
            let format = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            guard let context = CGContext(data: nil, width: width, height: grid.rows, bitsPerComponent: 32, bytesPerRow: width * 16,
                                          space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, bitmapInfo: format),
                  let output = context.data?.assumingMemoryBound(to: Float.self) else { return nil }
            var contribution = [Float](repeating: 0, count: width)
            weights.withUnsafeBufferPointer { kernel in
                strips.withUnsafeBufferPointer { rgb in
                    for row in 0..<grid.rows {
                        if Task.isCancelled { return }
                        let ceiling = output + (grid.rows - 1 - row) * width * 4
                        for band in 0..<(Self.bands.count - 1) {
                            let filter = kernel.baseAddress! + (row * (Self.bands.count - 1) + band) * (width + grid.columns - 1)
                            for channel in 0..<3 {
                                let input = rgb.baseAddress! + (band * 3 + channel + 1) * grid.columns - 1
                                vDSP_conv(filter, 1, input, -1, &contribution, 1, vDSP_Length(width), vDSP_Length(grid.columns))
                                vDSP_vadd(ceiling + channel, 4, contribution, 1, ceiling + channel, 4, vDSP_Length(width))
                            }
                        }
                    }
                }
            }
            return Task.isCancelled ? nil : context.makeImage()
        }
    }
}
