import Accelerate
import AppKit
import simd

/// A luminous rectangle lights two perpendicular matte surfaces. Both
/// receive the same samples of the picture, starting at opposite edges.
final class TheaterDiffuse {
    struct Surface {
        let layer = CALayer()
        let overlay = CALayer()

        init() {
            layer.anchorPoint = CGPoint(x: 0.5, y: 0)
            layer.addSublayer(overlay)
        }

        /// A point at depth z from the wall projects to distance C z / (D − z)
        /// from the joint, with lateral scale D / (D − z).
        func place(_ plane: Plane, grid: Grid, screen: CGRect, eye: CGFloat) {
            let joint = plane.joint(screen)
            let height = abs(joint - eye)
            let step = height / (Grid.distance * Double(Grid.depthSamples))
            let direction: CGFloat = plane.isFloor ? -1 : 1
            layer.bounds = CGRect(x: 0, y: 0, width: Double(Grid.width) * grid.step * screen.height,
                                  height: Double(plane.rows) * step)
            // The center of the first sample lies on the dark wall joint.
            layer.position = CGPoint(x: screen.midX, y: joint - direction * step / 2)
            var projection = CATransform3DMakeScale(1, direction, 1)
            projection.m24 = -1 / height
            layer.transform = projection
            overlay.frame = layer.bounds
        }
    }

    let ceiling = Surface()
    let floor = Surface()
    private var grid: Grid?
    private var screen = CGRect.zero
    private var eye: CGFloat = 0
    private var before: CGImage?
    private var after: CGImage?
    private var transport: Transport?
    private var pending: Task<Void, Never>?
    private static let executor = QueueTaskExecutor(label: "Timeline.TheaterDiffuse")

    /// Distances for the light calculation are in screen heights. The
    /// floor joint is halfway between the picture and its mirror image.
    nonisolated struct Plane: Equatable {
        let isFloor: Bool
        let clearance: Double
        let rows: Int

        /// Artistic approximation of a directional floor finish.
        var lateralScale: Double { isFloor ? 0.56 : 1 }

        /// Fine transverse ribs in room coordinates. Integrate the cosine over
        /// a texel so the grooves stay still as the field changes. Fold the
        /// material into the transport weights once, outside the frame loop.
        func reflectance(at depth: Double) -> Double {
            let pitch = 0.016
            let halfStep = Double.pi / (pitch * Double(Grid.depthSamples))
            let wave = cos(2 * .pi * depth / pitch) * (sin(halfStep) / halfStep)
            let rib = 0.76 - 0.24 * wave
            let finish = isFloor ? 0.112 : 0.145
            // Carry the pool of light farther across the floor toward the viewer.
            return finish * rib * exp(-(isFloor ? 3.4 : 4) * depth)
        }

        static func floorGap(_ screen: CGRect) -> CGFloat { min(6, 0.0075 * screen.height) }

        func joint(_ screen: CGRect) -> CGFloat {
            isFloor ? screen.minY - Self.floorGap(screen) : screen.maxY + clearance * screen.height
        }

        init(isFloor: Bool, screen: CGRect, bounds: CGRect, eye: CGFloat) {
            self.isFloor = isFloor
            let gap = Self.floorGap(screen)
            clearance = isFloor ? (gap / screen.height * 65536).rounded() / 65536 : 0.01
            let joint = isFloor ? screen.minY - gap : screen.maxY + clearance * screen.height
            let edge = isFloor ? bounds.minY : bounds.maxY
            let fraction = max(0, 1 - abs(joint - eye) / abs(edge - eye))
            // Overscan keeps the room in sight during the switch back to
            // full size, when even the area beyond the view is visible.
            let depth = Grid.distance * min(0.96, max(isFloor ? 0.5 : 0.25, 1.15 * fraction))
            rows = Int(ceil(depth * Double(Grid.depthSamples)))
        }
    }

    nonisolated struct Grid: Equatable {
        static let distance = 1.5
        static let width = 160
        static let depthSamples = 320
        let columns: Int
        let step: Double
        let ceiling: Plane
        let floor: Plane

        // In a very short view the controls can raise the whole screen
        // above the midpoint. Keep the eye between the two surfaces.
        static func eye(screen: CGRect, bounds: CGRect) -> CGFloat {
            min(screen.maxY, max(screen.minY, bounds.midY))
        }

        init(screen: CGRect, bounds: CGRect) {
            let eye = Self.eye(screen: screen, bounds: bounds)
            ceiling = Plane(isFloor: false, screen: screen, bounds: bounds, eye: eye)
            floor = Plane(isFloor: true, screen: screen, bounds: bounds, eye: eye)
            let width = max(2.5 * screen.width, 1.5 * bounds.width)
            columns = max(2, 2 * Int((0.5 * Double(Self.width) * screen.width / width).rounded()))
            // Ignore layout roundoff. Even at 8K this moves a screen
            // edge by less than a tenth of a pixel.
            let aspect = (screen.width / screen.height * 32768).rounded() / 32768
            step = aspect / CGFloat(columns)
        }
    }

    deinit { pending?.cancel() }

    func layout(screen: CGRect, bounds: CGRect, exiting: Bool = false) {
        self.screen = screen
        eye = Grid.eye(screen: screen, bounds: bounds)
        // Keep the wall joints attached to the screen even during a resize
        // or fade. The exiting room needs no new light transport calculation.
        if let displayed = transport?.grid { place(displayed) }
        if exiting, grid != nil { return }
        let next = Grid(screen: screen, bounds: bounds)
        if grid != next {
            grid = next
            update()
        }
    }

    private func place(_ grid: Grid) {
        ceiling.place(grid.ceiling, grid: grid, screen: screen, eye: eye)
        floor.place(grid.floor, grid: grid, screen: screen, eye: eye)
    }

    /// A pause blends its two diffuse fields in the compositor. Playhead
    /// movement alone never samples the pictures or filters them again.
    func show(_ first: CGImage?, blending second: CGImage?, mix: Float, dimming: Float) {
        for surface in [ceiling, floor] {
            surface.overlay.opacity = mix
            surface.layer.opacity = 1 - dimming
        }
        guard before !== first || after !== second else { return }
        before = first
        after = second
        update()
    }

    private func update() {
        for surface in [ceiling, floor] {
            if before == nil { surface.layer.contents = nil }
            if after == nil { surface.overlay.contents = nil }
        }
        guard let grid, before != nil || after != nil else {
            pending?.cancel()
            pending = nil
            return
        }
        // A fast scrub can replace the picture before the calculation
        // finishes. Keep one render in flight and only the newest input.
        guard pending == nil else { return }
        pending = Task { [weak self, before, after, transport] in
            let images = await Self.render(grid: grid, cached: transport, before: before, after: after)
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            if let (transport, first, second) = images {
                self.transport = transport
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.place(grid)
                if self.before != nil {
                    self.ceiling.layer.contents = first?.ceiling
                    self.floor.layer.contents = first?.floor
                }
                if self.after != nil {
                    self.ceiling.overlay.contents = second?.ceiling
                    self.floor.overlay.contents = second?.floor
                }
                CATransaction.commit()
            }
            if self.grid != grid || self.before !== before || self.after !== after {
                self.update()
            }
        }
    }

    func settled() async {
        while let pending { await pending.value }
    }

    nonisolated struct Fields {
        let ceiling: CGImage
        let floor: CGImage
    }

    @concurrent private static func render(
        grid: Grid, cached: Transport?, before: CGImage?, after: CGImage?
    ) async -> (Transport, Fields?, Fields?)? {
        await withTaskExecutorPreference(executor) {
            guard !Task.isCancelled else { return nil }
            let transport = if let cached, cached.grid == grid { cached } else { Transport(grid: grid) }
            guard !Task.isCancelled else { return nil }
            let first = before.flatMap(transport.image)
            guard !Task.isCancelled else { return nil }
            return (transport, first, before === after ? first : after.flatMap(transport.image))
        }
    }

    /// The view factor of a patch depends on its distance from a column,
    /// equally to either side. Reuse a matrix of those weights for every
    /// picture, with one row per depth and one column per band and distance.
    nonisolated struct Transport {
        let grid: Grid
        private let ceiling: [Float]
        private let floor: [Float]
        private static let bands = [0, 1, 2, 4, 8, 16, 32, 64]
        private static let height = 64

        /// The two cosines in the area form of the light transport equation
        /// are z/r at the screen and q/r at the receiver (PBRT, 4e, §13.1).
        /// Integrate z q / (π r⁴) over the patch. q is distance to the plane.
        static func viewFactor(z: Double, left: Double, right: Double, top: Double, bottom: Double) -> Double {
            func edge(_ q: Double) -> Double {
                let d = sqrt(z * z + q * q)
                return z / d * (atan2(right, d) - atan2(left, d))
            }
            return (edge(top) - edge(bottom)) / (2 * .pi)
        }

        init(grid: Grid) {
            self.grid = grid
            ceiling = Self.weights(plane: grid.ceiling, grid: grid)
            floor = Self.weights(plane: grid.floor, grid: grid)
        }

        private static func weights(plane: Plane, grid: Grid) -> [Float] {
            let count = (Grid.width + grid.columns) / 2
            // Integrating between x / s limits gives the normalized kernel K(x / s) / s,
            // concentrating the same light below its source at every depth.
            let columnWidth = grid.step / plane.lateralScale
            var weights = [Float](repeating: 0, count: plane.rows * (Self.bands.count - 1) * count)
            for row in 0..<plane.rows {
                if Task.isCancelled { break }
                let z = Double(row) / Double(Grid.depthSamples)
                let reflectance = plane.reflectance(at: z)
                for band in 0..<(Self.bands.count - 1) {
                    let a = plane.clearance + Double(Self.bands[band]) / Double(Self.height)
                    let b = plane.clearance + Double(Self.bands[band + 1]) / Double(Self.height)
                    let index = ((plane.rows - 1 - row) * (Self.bands.count - 1) + band) * count
                    for offset in 0..<count {
                        let x = Double(offset) * columnWidth
                        let factor = Self.viewFactor(z: z, left: x - columnWidth / 2, right: x + columnWidth / 2, top: a, bottom: b)
                        weights[index + offset] = Float(factor * reflectance)
                    }
                }
            }
            return weights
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

        /// Map each sample before averaging the 4 × 4 patch. Applying the
        /// curve to the mean would make a small highlight much brighter
        /// when it straddles two dark patches.
        private func sample(_ image: CGImage) -> (ceiling: [SIMD4<Float>], floor: [SIMD4<Float>])? {
            let width = grid.columns * 4, height = Self.height * 4
            let samples = samples(of: image, width: width, height: height)
            let format = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard !Task.isCancelled,
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 32, bytesPerRow: width * 16,
                                          space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, bitmapInfo: format),
                  let pixels = context.data?.assumingMemoryBound(to: SIMD4<Float>.self) else { return nil }
            context.setBlendMode(.copy)
            context.draw(samples, in: CGRect(x: 0, y: 0, width: width, height: height))
            var top = [SIMD4<Float>](repeating: .zero, count: grid.columns * Self.height)
            var bottom = [SIMD4<Float>](repeating: .zero, count: grid.columns * Self.height)
            defer { withExtendedLifetime(context) {} }
            for row in 0..<Self.height {
                if Task.isCancelled { return nil }
                for column in 0..<grid.columns {
                    var ceiling = SIMD3<Float>.zero, floor = SIMD3<Float>.zero
                    for y in 0..<4 {
                        let start = (row * 4 + y) * width + column * 4
                        for x in 0..<4 {
                            let rgba = pixels[start + x]
                            let light = Self.roomLight(SIMD3(rgba.x, rgba.y, rgba.z))
                            ceiling += light.ceiling
                            floor += light.floor
                        }
                    }
                    let index = row * grid.columns + column
                    top[index] = SIMD4(ceiling / 16, 0)
                    bottom[index] = SIMD4(floor / 16, 0)
                }
            }
            return (top, bottom)
        }

        /// Reinhard's R(x) = x / (1 + x), normalized at white. Scale all
        /// channels by the same factor to keep hue. Limit only the input
        /// to the gain so extended sRGB keeps values outside the unit cube.
        static func roomLight(_ rgb: SIMD3<Float>) -> (ceiling: SIMD3<Float>, floor: SIMD3<Float>) {
            let peak = min(1, max(0, simd_reduce_max(rgb)))
            func expose(_ scale: Float) -> SIMD3<Float> {
                rgb * (1.16 * (1 + scale) / (1 + scale * peak))
            }
            // The darker floor needs more light from shadows. Use fixed
            // exposures so a bright window cannot dim the rest of the room.
            return (expose(10), expose(70))
        }

        func image(_ source: CGImage) -> Fields? {
            guard let pixels = sample(source), !Task.isCancelled,
                  let top = field(pixels.ceiling, plane: grid.ceiling, weights: ceiling), !Task.isCancelled,
                  let bottom = field(pixels.floor, plane: grid.floor, weights: floor) else { return nil }
            return Fields(ceiling: top, floor: bottom)
        }

        private func field(_ pixels: [SIMD4<Float>], plane: Plane, weights: [Float]) -> CGImage? {
            let width = Grid.width
            let count = (width + grid.columns) / 2
            let steps = (Self.bands.count - 1) * count
            // Group the source by distance from each receiving column. The
            // same view factor applies to a point on either side of it.
            var strips = [SIMD4<Float>](repeating: .zero, count: grid.columns)
            // A shifted strip can add into a cell its opposite never reached.
            // Every cell must start at zero for each picture.
            var columns = [SIMD4<Float>](repeating: .zero, count: steps * width)
            for band in 0..<(Self.bands.count - 1) {
                if Task.isCancelled { return nil }
                for column in strips.indices { strips[column] = .zero }
                let range = Self.bands[band]..<Self.bands[band + 1]
                for row in range {
                    let source = plane.isFloor ? Self.height - row - 1 : row
                    for column in 0..<grid.columns {
                        strips[column] += pixels[source * grid.columns + column] / Float(range.count)
                    }
                }
                // Write each row in order. At each distance the two
                // contributions are opposite shifts of the same strip.
                let margin = (width - grid.columns) / 2
                for distance in 0..<count {
                    let start = (band * count + distance) * width + margin
                    let length = min(grid.columns, count - distance)
                    for i in 0..<length {
                        columns[start + distance + i] = strips[i]
                    }
                    if distance == 0 { continue }
                    for i in (grid.columns - length)..<grid.columns {
                        columns[start - distance + i] += strips[i]
                    }
                }
            }
            let format = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            guard let context = CGContext(data: nil, width: width, height: plane.rows, bitsPerComponent: 32, bytesPerRow: width * 16,
                                          space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, bitmapInfo: format),
                  let output = context.data?.assumingMemoryBound(to: Float.self) else { return nil }
            guard !Task.isCancelled else { return nil }
            columns.withUnsafeBytes { bytes in
                let values = bytes.bindMemory(to: Float.self)
                vDSP_mmul(weights, 1, values.baseAddress!, 1, output, 1,
                          vDSP_Length(plane.rows), vDSP_Length(4 * width), vDSP_Length(steps))
            }
            return Task.isCancelled ? nil : context.makeImage()
        }
    }
}
