import Accelerate
import CoreML

/// Takes echo out of a microphone signal with DTLN-aec 512 (Westhausen and Meyer, "Acoustic
/// Echo Cancellation with the Dual-Signal Transformation LSTM Network", ICASSP 2021), run on
/// Core ML as its publisher runs it (`run_aec.py`).
///
/// The signals go in blocks of 512 samples (32 ms) every 128 samples (8 ms). The first model
/// takes the magnitudes of a microphone block's spectrum and of the reference block's and
/// gives a mask of the microphone's spectrum; the masked block goes back into time, and the
/// second model takes it and the reference block and gives an output block. The output blocks
/// are added up with their overlap. Each model keeps the states of its two LSTM layers from
/// step to step. The first model depends only on the blocks and its own states, so each model
/// is run over up to `stepsPerCall` steps in one call, with the same result as one step at a
/// time and a small part of the cost.
///
/// Both models compute in 32-bit floating point on the processor: their states carry from
/// step to step, and 16-bit arithmetic would drift from the published model. The actor runs
/// the models for one piece at a time, as Core ML asks of a model; a run keeps its memory
/// between pieces as values (`Run`).
actor DTLNEchoCanceller: EchoCanceller {
    static let blockLength = 512
    static let blockShift = 128
    /// The bins of a block's spectrum, from 0 to half the sample rate.
    static let binCount = blockLength / 2 + 1
    /// How many steps one call of a model runs: 8 seconds of sound.
    static let stepsPerCall = 1000
    /// The values of one model's states: two LSTM layers of 512.
    fileprivate static let stateCount = 2 * 512

    /// The part of a block that the next blocks overlap: an output sample is whole once the
    /// blocks over it have all been run, the last of which ends this far past it.
    static let settlingLength = blockLength - blockShift

    nonisolated let identifier: String
    nonisolated var settlingLength: Int { Self.settlingLength }
    private let models: Models
    private let fft = BlockFFT()

    init(identifier: String, maskModelURL: URL, blockModelURL: URL) throws {
        self.identifier = identifier
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        models = Models(
            mask: try MLModel(contentsOf: maskModelURL, configuration: configuration),
            block: try MLModel(contentsOf: blockModelURL, configuration: configuration)
        )
    }

    nonisolated func run() -> any EchoCancellerRun {
        Run(canceller: self)
    }

    /// The two models: the first gives the mask of the microphone's spectrum, the second the
    /// output block.
    private nonisolated struct Models {
        let mask: MLModel
        let block: MLModel
    }

    /// One run over a signal that may come in pieces, as `run_aec.py` runs over a file: the
    /// output of everything given, once finished, is the published output of the whole.
    nonisolated struct Run: EchoCancellerRun {
        let canceller: DTLNEchoCanceller
        fileprivate var memory = Memory()

        mutating func process(_ microphone: ArraySlice<Float>, reference: ArraySlice<Float>) async throws -> [Float] {
            precondition(microphone.count == reference.count)
            let (memory, output) = try await canceller.process(memory, microphone: microphone, reference: reference)
            self.memory = memory
            return output
        }

        /// Runs the blocks over the last samples with silence after them, as the published code
        /// ends a signal, so that every sample given has its output.
        mutating func finish() async throws -> [Float] {
            let rest = memory.given - memory.produced
            guard rest > 0 else { return [] }
            let silence = [Float](repeating: 0, count: DTLNEchoCanceller.blockLength)[...]
            let given = memory.given
            let (memory, output) = try await canceller.process(memory, microphone: silence, reference: silence)
            self.memory = memory
            self.memory.given = given
            self.memory.produced = given
            return Array(output.prefix(rest))
        }
    }

    /// What a run keeps from one piece to the next.
    fileprivate nonisolated struct Memory: Sendable {
        /// The samples from the start of the next block on. A run begins with 768 zeros: the
        /// published code puts 384 zeros before the signal and reads it through a buffer of
        /// 512 that starts as zeros.
        var microphone = [Float](repeating: 0, count: 2 * (blockLength - blockShift))
        var reference = [Float](repeating: 0, count: 2 * (blockLength - blockShift))
        /// The states each model gave for its next call: hidden, then cell.
        var maskStates = [Float](repeating: 0, count: 2 * stateCount)
        var blockStates = [Float](repeating: 0, count: 2 * stateCount)
        /// What the blocks so far add to the next 384 samples of output.
        var overlap = [Float](repeating: 0, count: blockLength - blockShift)
        /// The output samples still to drop at the start, so that each output sample is that
        /// of the input sample at its place: the 768 zeros before the signal. The published code
        /// drops 384, which leaves its output 384 samples (24 ms) behind its input.
        var leading = 2 * (blockLength - blockShift)
        var given = 0
        var produced = 0
    }

    /// Runs the blocks that the samples given so far complete, and returns what the run keeps
    /// and the output they settle.
    private func process(_ memory: Memory, microphone: ArraySlice<Float>, reference: ArraySlice<Float>) throws -> (Memory, [Float]) {
        var memory = memory
        memory.microphone.append(contentsOf: microphone)
        memory.reference.append(contentsOf: reference)
        memory.given += microphone.count
        let count = memory.microphone.count < Self.blockLength ? 0 : (memory.microphone.count - Self.blockLength) / Self.blockShift + 1
        var output: [Float] = []
        output.reserveCapacity(count * Self.blockShift)
        for start in stride(from: 0, to: count, by: Self.stepsPerCall) {
            let blocks = try Self.run(start..<min(start + Self.stepsPerCall, count), of: &memory, models: models, fft: fft)
            for block in 0..<(blocks.count / Self.blockLength) {
                var sum = Array(blocks[(block * Self.blockLength)..<((block + 1) * Self.blockLength)])
                vDSP.add(sum[0..<memory.overlap.count], memory.overlap, result: &sum[0..<memory.overlap.count])
                output.append(contentsOf: sum[0..<Self.blockShift])
                memory.overlap = Array(sum[Self.blockShift...])
            }
        }
        memory.microphone.removeFirst(count * Self.blockShift)
        memory.reference.removeFirst(count * Self.blockShift)
        let dropped = min(memory.leading, output.count)
        memory.leading -= dropped
        memory.produced += output.count - dropped
        return (memory, Array(output[dropped...]))
    }

    /// The output blocks of the blocks starting at `steps` times the shift, one after another.
    private nonisolated static func run(_ steps: Range<Int>, of memory: inout Memory, models: Models, fft: BlockFFT) throws -> [Float] {
        let count = steps.count
        let binCount = Self.binCount
        let blockLength = Self.blockLength
        let microphoneMagnitudes = try MLMultiArray(shape: [1, NSNumber(value: count), NSNumber(value: binCount)], dataType: .float32)
        let referenceMagnitudes = try MLMultiArray(shape: [1, NSNumber(value: count), NSNumber(value: binCount)], dataType: .float32)
        let referenceBlocks = try MLMultiArray(shape: [1, NSNumber(value: count), NSNumber(value: blockLength)], dataType: .float32)
        var spectra = BlockFFT.Spectra(count: count)
        microphoneMagnitudes.withUnsafeMutableBufferPointer(ofType: Float.self) { magnitudes, _ in
            for step in 0..<count {
                let start = (steps.lowerBound + step) * Self.blockShift
                fft.forward(memory.microphone[start..<(start + blockLength)], into: &spectra, at: step)
                spectra.magnitudes(at: step, into: magnitudes, at: step * binCount)
            }
        }
        referenceMagnitudes.withUnsafeMutableBufferPointer(ofType: Float.self) { magnitudes, _ in
            referenceBlocks.withUnsafeMutableBufferPointer(ofType: Float.self) { blocks, _ in
                var referenceSpectra = BlockFFT.Spectra(count: 1)
                for step in 0..<count {
                    let start = (steps.lowerBound + step) * Self.blockShift
                    let block = memory.reference[start..<(start + blockLength)]
                    fft.forward(block, into: &referenceSpectra, at: 0)
                    referenceSpectra.magnitudes(at: 0, into: magnitudes, at: step * binCount)
                    _ = UnsafeMutableBufferPointer(rebasing: blocks[(step * blockLength)...]).initialize(from: block)
                }
            }
        }

        let masked = try models.mask.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "microphone": microphoneMagnitudes, "reference": referenceMagnitudes,
            "hidden": try Self.state(memory.maskStates[0..<Self.stateCount]),
            "cell": try Self.state(memory.maskStates[Self.stateCount...]),
        ]))
        memory.maskStates = try Self.values(of: masked.array("newHidden")) + Self.values(of: masked.array("newCell"))
        let masks = try Self.values(of: masked.array("mask"), steps: count, width: binCount)

        let estimated = try MLMultiArray(shape: [1, NSNumber(value: count), NSNumber(value: blockLength)], dataType: .float32)
        estimated.withUnsafeMutableBufferPointer(ofType: Float.self) { blocks, _ in
            masks.withUnsafeBufferPointer { masks in
                for step in 0..<count {
                    spectra.multiply(at: step, by: UnsafeBufferPointer(rebasing: masks[(step * binCount)..<((step + 1) * binCount)]))
                    fft.inverse(&spectra, at: step, into: UnsafeMutableBufferPointer(rebasing: blocks[(step * blockLength)..<((step + 1) * blockLength)]))
                }
            }
        }

        let decoded = try models.block.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "microphone": estimated, "reference": referenceBlocks,
            "hidden": try Self.state(memory.blockStates[0..<Self.stateCount]),
            "cell": try Self.state(memory.blockStates[Self.stateCount...]),
        ]))
        memory.blockStates = try Self.values(of: decoded.array("newHidden")) + Self.values(of: decoded.array("newCell"))
        return try Self.values(of: decoded.array("output"), steps: count, width: blockLength)
    }

    /// A model's state input, of shape [2, 1, 512], from its values in order.
    private nonisolated static func state(_ values: ArraySlice<Float>) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [2, 1, 512], dataType: .float32)
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            _ = buffer.initialize(from: values)
        }
        return array
    }

    /// The values of a state output, of shape [2, 1, 512], in order, whatever its strides.
    private nonisolated static func values(of array: MLMultiArray) throws -> [Float] {
        guard array.dataType == .float32, array.shape.map(\.intValue) == [2, 1, 512] else { throw CocoaError(.coderInvalidValue) }
        let layerStride = array.strides[0].intValue
        let valueStride = array.strides[2].intValue
        return array.withUnsafeBufferPointer(ofType: Float.self) { buffer in
            var values = [Float](repeating: 0, count: stateCount)
            for layer in 0..<2 {
                for index in 0..<512 { values[layer * 512 + index] = buffer[layer * layerStride + index * valueStride] }
            }
            return values
        }
    }

    /// The values of an output of shape [1, steps, width], in order, whatever its strides.
    private nonisolated static func values(of array: MLMultiArray, steps: Int, width: Int) throws -> [Float] {
        guard array.dataType == .float32, array.shape.map(\.intValue) == [1, steps, width] else {
            throw CocoaError(.coderInvalidValue)
        }
        let stepStride = array.strides[1].intValue
        let valueStride = array.strides[2].intValue
        return array.withUnsafeBufferPointer(ofType: Float.self) { buffer in
            var values = [Float](repeating: 0, count: steps * width)
            for step in 0..<steps {
                for index in 0..<width { values[step * width + index] = buffer[step * stepStride + index * valueStride] }
            }
            return values
        }
    }
}

private nonisolated extension MLFeatureProvider {
    func array(_ name: String) throws -> MLMultiArray {
        guard let array = featureValue(for: name)?.multiArrayValue else { throw CocoaError(.coderValueNotFound) }
        return array
    }
}
