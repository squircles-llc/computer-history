import Accelerate
import CoreML

/// The second part of the finder (`LayoutFinder`), in 32 bits on the processor: the choice of the 300 places of the screen
/// with the best scores as queries, and the six decoder layers that move a box for each and score it.
///
/// The arithmetic is PP-DocLayoutV4's own decoder's. A layer lets the queries read each other, then lets each read the
/// first part's values at 96 places around its box, and then moves the box. Only those places are read, so the first
/// part's results, about 48 MB in 16 bits, are neither converted nor copied; Core ML does both for the same decoder, which took more
/// than half of its time. The products of matrices are Accelerate's.
///
/// One decoder works on one frame at a time, in memory of its own (about 3 MB) that it keeps from one frame to the next.
nonisolated final class LayoutDecoder {
    private static let queryCount = 300
    /// The length of what is known of a query or a place.
    private static let width = 256
    private static let headCount = 8
    private static let headWidth = 32
    private static let layerCount = 6
    /// The numbers of a box: the centre, then the four corners.
    private static let boxLength = 10
    /// The levels of the first part's results: square grids, one after the other.
    private static let sides = [100, 50, 25]
    private static let levelStarts = [0, 10_000, 12_500]
    private static let placeCount = 13_125
    /// How many places a head reads on each level.
    private static let pointCount = 4

    private struct Linear {
        let weight: UnsafePointer<Float>, bias: UnsafePointer<Float>
        let inputs: Int, outputs: Int

        init(_ weights: ModelWeights, _ name: String, _ inputs: Int, _ outputs: Int) throws {
            weight = try weights.values(name + ".weight", shape: [outputs, inputs])
            bias = try weights.values(name + ".bias", shape: [outputs])
            self.inputs = inputs
            self.outputs = outputs
        }
    }

    private struct Norm {
        let weight: UnsafePointer<Float>, bias: UnsafePointer<Float>

        init(_ weights: ModelWeights, _ name: String) throws {
            weight = try weights.values(name + ".weight", shape: [LayoutDecoder.width])
            bias = try weights.values(name + ".bias", shape: [LayoutDecoder.width])
        }
    }

    private struct Layer {
        let query, key, value, selfOutput: Linear
        let selfNorm: Norm
        let offsets, shares, crossOutput: Linear
        let crossNorm: Norm
        let widen, narrow: Linear
        let finalNorm: Norm
        let box: [Linear]

        init(_ weights: ModelWeights, _ index: Int) throws {
            let layer = "layers.\(index).", width = LayoutDecoder.width
            let reads = LayoutDecoder.headCount * LayoutDecoder.sides.count * LayoutDecoder.pointCount
            query = try Linear(weights, layer + "self_attn.q_proj", width, width)
            key = try Linear(weights, layer + "self_attn.k_proj", width, width)
            value = try Linear(weights, layer + "self_attn.v_proj", width, width)
            selfOutput = try Linear(weights, layer + "self_attn.out_proj", width, width)
            selfNorm = try Norm(weights, layer + "self_attn_layer_norm")
            offsets = try Linear(weights, layer + "encoder_attn.sampling_offsets", width, reads * 2)
            shares = try Linear(weights, layer + "encoder_attn.attention_weights", width, reads)
            crossOutput = try Linear(weights, layer + "encoder_attn.output_proj", width, width)
            crossNorm = try Norm(weights, layer + "encoder_attn_layer_norm")
            widen = try Linear(weights, layer + "fc1", width, 1024)
            narrow = try Linear(weights, layer + "fc2", 1024, width)
            finalNorm = try Norm(weights, layer + "final_layer_norm")
            box = try [(0, width, width), (1, width, width), (2, width, LayoutDecoder.boxLength)].map {
                try Linear(weights, "bbox_embed.\(index).layers.\($0.0)", $0.1, $0.2)
            }
        }
    }

    private typealias Room = UnsafeMutablePointer<Float>

    /// Holds what the layers point into.
    private let weights: ModelWeights
    private let layers: [Layer]
    private let position: [Linear]
    private let classes: Linear

    /// What is known of each query, its box, and what its box adds to it.
    private let hidden, box, placed: Room
    /// Steps between them.
    private let a, b, c, d, wide, move, logits, attention: Room
    private let rooms: [Room]

    init(weights: ModelWeights) throws {
        self.weights = weights
        layers = try (0..<Self.layerCount).map { try Layer(weights, $0) }
        position = try [Linear(weights, "query_pos_head.layers.0", Self.boxLength, Self.width * 2), Linear(weights, "query_pos_head.layers.1", Self.width * 2, Self.width)]
        classes = try Linear(weights, "class_embed.\(Self.layerCount - 1)", Self.width, LayoutFinder.classNames.count)
        let lengths = [Self.width, Self.boxLength, Self.width, Self.width, Self.width, Self.width, Self.width, 1024, Self.boxLength, LayoutFinder.classNames.count, Self.queryCount]
        rooms = lengths.map {
            let room = Room.allocate(capacity: Self.queryCount * $0)
            room.initialize(repeating: 0, count: Self.queryCount * $0)
            return room
        }
        (hidden, box, placed, a, b, c, d) = (rooms[0], rooms[1], rooms[2], rooms[3], rooms[4], rooms[5], rooms[6])
        (wide, move, logits, attention) = (rooms[7], rooms[8], rooms[9], rooms[10])
    }

    deinit {
        for room in rooms { room.deallocate() }
    }

    /// Runs the decoder on the first part's results for one screen: for each place its features (`m0`), its scores (`m1`)
    /// and its box (`m2`), and the values each layer reads (`m3` to `m8`).
    /// - Returns: The scores for each class and the box of each query.
    func run(on maps: any MLFeatureProvider) throws -> (logits: [[Float]], boxes: [[Float]]) {
        func map(_ index: Int, _ width: Int) throws -> MLMultiArray {
            guard let array = maps.featureValue(for: "m\(index)")?.multiArrayValue, array.dataType == .float16,
                  array.shape == [1, NSNumber(value: Self.placeCount), NSNumber(value: width)], array.strides[2] == 1
            else { throw CocoaError(.featureUnsupported) }
            return array
        }
        let count = Self.queryCount, size = vDSP_Length(count * Self.width)
        let best = try Self.bestPlaces(try map(1, LayoutFinder.classNames.count))
        Self.copy(best, of: try map(0, Self.width), width: Self.width, to: hidden)
        Self.copy(best, of: try map(2, Self.boxLength), width: Self.boxLength, to: box)
        for index in 0..<count * Self.boxLength { box[index] = 1 / (1 + exp(-box[index])) }

        for (index, layer) in layers.enumerated() {
            apply(position[0], box, to: wide, clipped: true)
            apply(position[1], wide, to: placed)
            // The queries read each other.
            vDSP_vadd(hidden, 1, placed, 1, d, 1, size)
            apply(layer.query, d, to: a)
            apply(layer.key, d, to: b)
            apply(layer.value, hidden, to: c)
            attend()
            apply(layer.selfOutput, d, to: a)
            add(a, layer.selfNorm)
            // Each reads the screen around its box.
            vDSP_vadd(hidden, 1, placed, 1, d, 1, size)
            apply(layer.offsets, d, to: a)
            apply(layer.shares, d, to: b)
            let reads = Self.sides.count * Self.pointCount
            Self.softmax(b, rows: count * Self.headCount, length: reads)
            read(try map(3 + index, Self.width))
            apply(layer.crossOutput, c, to: a)
            add(a, layer.crossNorm)
            apply(layer.widen, hidden, to: wide, clipped: true)
            apply(layer.narrow, wide, to: a)
            add(a, layer.finalNorm)
            // The box moves, in the space before the sigmoid.
            apply(layer.box[0], hidden, to: a, clipped: true)
            apply(layer.box[1], a, to: b, clipped: true)
            apply(layer.box[2], b, to: move)
            for place in 0..<count * Self.boxLength {
                let value = min(max(box[place], 0), 1)
                box[place] = 1 / (1 + exp(-(move[place] + log(max(value, 1e-5) / max(1 - value, 1e-5)))))
            }
        }
        apply(classes, hidden, to: logits)
        func rows(_ room: Room, _ length: Int) -> [[Float]] {
            (0..<count).map { Array(UnsafeBufferPointer(start: room + $0 * length, count: length)) }
        }
        return (rows(logits, classes.outputs), rows(box, Self.boxLength))
    }

    // MARK: Queries

    /// The places with the highest score for any class, the best first; of equal ones, the earlier.
    static func bestPlaces(_ scores: MLMultiArray) throws -> [Int] {
        let stride = scores.strides[1].intValue, classCount = scores.shape[2].intValue
        precondition((16...32).contains(classCount), "A row of scores is read as its first 16 and its last 16.")
        let highest = scores.withUnsafeBufferPointer(ofType: Float16.self) { scores in
            let base = UnsafeRawPointer(scores.baseAddress!)
            return (0..<placeCount).map { place -> Float in
                let row = base + place * stride * MemoryLayout<Float16>.stride
                let first = row.loadUnaligned(as: SIMD16<Float16>.self)
                let last = row.loadUnaligned(fromByteOffset: (classCount - 16) * MemoryLayout<Float16>.stride, as: SIMD16<Float16>.self)
                return Float(pointwiseMax(first, last).max())
            }
        }
        // The score that enough places reach; then only those are put in order.
        var sorted = highest
        vDSP_vsort(&sorted, vDSP_Length(placeCount), -1)
        let least = sorted[queryCount - 1]
        let best = highest.indices.filter { highest[$0] >= least }
            .sorted { highest[$0] != highest[$1] ? highest[$0] > highest[$1] : $0 < $1 }
            .prefix(queryCount)
        // Scores that are not numbers reach nothing.
        guard best.count == queryCount else { throw CocoaError(.featureUnsupported) }
        return Array(best)
    }

    private static func copy(_ places: [Int], of map: MLMultiArray, width: Int, to room: Room) {
        let stride = map.strides[1].intValue
        map.withUnsafeBufferPointer(ofType: Float16.self) { values in
            for (query, place) in places.enumerated() {
                for index in 0..<width { room[query * width + index] = Float(values[place * stride + index]) }
            }
        }
    }

    // MARK: Steps of a layer, each for all queries

    private func apply(_ linear: Linear, _ input: Room, to output: Room, clipped: Bool = false) {
        let count = Self.queryCount
        for query in 0..<count { (output + query * linear.outputs).update(from: linear.bias, count: linear.outputs) }
        cblas_sgemm(
            CblasRowMajor, CblasNoTrans, CblasTrans, Int32(count), Int32(linear.outputs), Int32(linear.inputs),
            1, input, Int32(linear.inputs), linear.weight, Int32(linear.inputs), 1, output, Int32(linear.outputs)
        )
        if clipped {
            var zero: Float = 0
            vDSP_vthres(output, 1, &zero, output, 1, vDSP_Length(count * linear.outputs))
        }
    }

    /// Adds to what is known of the queries, and brings each to a mean of 0 and a variance of 1 before its own scale and offset.
    private func add(_ more: Room, _ norm: Norm) {
        let width = vDSP_Length(Self.width)
        vDSP_vadd(hidden, 1, more, 1, hidden, 1, vDSP_Length(Self.queryCount) * width)
        for query in 0..<Self.queryCount {
            let row = hidden + query * Self.width
            var mean: Float = 0, variance: Float = 0
            vDSP_meanv(row, 1, &mean, width)
            var opposite = -mean
            vDSP_vsadd(row, 1, &opposite, row, 1, width)
            vDSP_measqv(row, 1, &variance, width)
            var scale = 1 / (variance + 1e-5).squareRoot()
            vDSP_vsmul(row, 1, &scale, row, 1, width)
            vDSP_vma(row, 1, norm.weight, 1, norm.bias, 1, row, 1, width)
        }
    }

    /// The attention of the queries (`a`) to the keys (`b`), as the values (`c`) it gives, in `d`.
    private func attend() {
        let count = Int32(Self.queryCount), head = Int32(Self.headWidth), width = Int32(Self.width)
        let scale = 1 / Float(Self.headWidth).squareRoot()
        for start in stride(from: 0, to: Self.width, by: Self.headWidth) {
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, count, count, head, scale, a + start, width, b + start, width, 0, attention, count)
            Self.softmax(attention, rows: Self.queryCount, length: Self.queryCount)
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, count, head, count, 1, attention, count, c + start, width, 0, d + start, width)
        }
    }

    private static func softmax(_ values: Room, rows: Int, length: Int) {
        let size = vDSP_Length(length)
        for row in 0..<rows {
            var highest: Float = 0
            vDSP_maxv(values + row * length, 1, &highest, size)
            highest = -highest
            vDSP_vsadd(values + row * length, 1, &highest, values + row * length, 1, size)
        }
        var total = Int32(rows * length)
        vvexpf(values, values, &total)
        for row in 0..<rows {
            var sum: Float = 0
            vDSP_sve(values + row * length, 1, &sum, size)
            sum = 1 / sum
            vDSP_vsmul(values + row * length, 1, &sum, values + row * length, 1, size)
        }
    }

    /// For each head of each query, the sum of the values at its places on the three levels, by their shares (`b`), in `c`.
    /// A place is an offset (`a`) from the box's centre, as a share of the box, and its value is interpolated between the
    /// four around it; outside the grid there is nothing.
    private func read(_ values: MLMultiArray) {
        typealias Half = SIMD16<Float16>
        let stride = values.strides[1].intValue, reads = Self.sides.count * Self.pointCount, element = MemoryLayout<Float16>.stride
        values.withUnsafeBufferPointer(ofType: Float16.self) { values in
            let base = UnsafeRawPointer(values.baseAddress!)
            for query in 0..<Self.queryCount {
                let box = self.box + query * Self.boxLength
                let xs = SIMD4(box[2], box[4], box[6], box[8]), ys = SIMD4(box[3], box[5], box[7], box[9])
                let width = xs.max() - xs.min(), height = ys.max() - ys.min()
                for head in 0..<Self.headCount {
                    let first = (query * Self.headCount + head) * reads
                    var low = SIMD16<Float>.zero, high = SIMD16<Float>.zero
                    for read in 0..<reads {
                        let level = read / Self.pointCount, side = Self.sides[level], share = b[first + read]
                        let offset = a + (first + read) * 2
                        let x = (box[0] + offset[0] / Float(Self.pointCount) * width * 0.5) * Float(side) - 0.5
                        let y = (box[1] + offset[1] / Float(Self.pointCount) * height * 0.5) * Float(side) - 0.5
                        let left = x.rounded(.down), top = y.rounded(.down)
                        for corner in 0..<4 {
                            let column = left + Float(corner & 1), row = top + Float(corner >> 1)
                            guard column >= 0, row >= 0, column <= Float(side - 1), row <= Float(side - 1) else { continue }
                            let weight = (1 - abs(x - column)) * (1 - abs(y - row)) * share
                            let place = Self.levelStarts[level] + Int(row) * side + Int(column)
                            let value = base + (place * stride + head * Self.headWidth) * element
                            low += SIMD16<Float>(value.loadUnaligned(as: Half.self)) * weight
                            high += SIMD16<Float>(value.loadUnaligned(fromByteOffset: 16 * element, as: Half.self)) * weight
                        }
                    }
                    let sum = UnsafeMutableRawPointer(c + query * Self.width + head * Self.headWidth)
                    sum.storeBytes(of: low, as: SIMD16<Float>.self)
                    sum.storeBytes(of: high, toByteOffset: 16 * MemoryLayout<Float>.stride, as: SIMD16<Float>.self)
                }
            }
        }
    }
}
