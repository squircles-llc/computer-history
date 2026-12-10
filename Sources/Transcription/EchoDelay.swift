import Accelerate

/// Finds how much later the microphone hears what the Mac plays, with the generalized
/// cross-correlation with phase transform (GCC-PHAT; Knapp and Carter, "The Generalized
/// Correlation Method for Estimation of Time Delay", 1976), over a recording from its start.
///
/// The cross-power spectrum of the two signals is estimated by adding it up over segments
/// (Welch's averaged estimate), so that a recording of any length takes the same memory, and a
/// recording that grows adds a segment at a time: segment `k` holds the microphone's samples
/// from `k * span` to `(k + 1) * span` and the reference from `longest` samples before them,
/// so that every delay up to `longest` sees all the segment's microphone samples, in a
/// transform of `segmentLength` points. The sum is weighted by the inverse of its magnitude
/// (the phase transform), and the delay is where the correlation that follows is largest. A
/// recording of up to about a minute is one segment.
nonisolated struct EchoDelay {
    /// The longest delay looked for: 3 seconds, more than a speaker that buffers (AirPlay
    /// speakers buffer about 2 s) adds.
    static let longest = 3 * SoundTrack.sampleRate
    /// The points of one segment's transform: 2^20, 65.5 seconds.
    static let segmentLength = 1 << 20
    /// The microphone samples of one segment.
    static let span = segmentLength - longest

    /// The cross-power spectrum of the segments added so far, in vDSP's packed form.
    private var real = [Float](repeating: 0, count: segmentLength / 2)
    private var imaginary = [Float](repeating: 0, count: segmentLength / 2)
    /// How many whole segments, from the first, are in the sum.
    private(set) var segmentCount = 0
    /// The transform of a segment. Made once: making it takes more than ten transforms do.
    private let setup: vDSP.FFT<DSPSplitComplex>

    init() {
        guard let setup = vDSP.FFT(log2n: vDSP_Length(Self.segmentLength.trailingZeroBitCount), radix: .radix2, ofType: DSPSplitComplex.self) else {
            preconditionFailure("vDSP has no FFT of \(Self.segmentLength) points")
        }
        self.setup = setup
    }

    /// Adds the next whole segment: the microphone's `span` samples of segment `segmentCount`,
    /// and the reference's from `longest` samples before them (fewer at the recording's start).
    mutating func addSegment(microphone: ArraySlice<Float>, reference: ArraySlice<Float>) {
        precondition(microphone.count == Self.span)
        let (real, imaginary) = Self.crossSpectrum(microphone: microphone, reference: reference, setup: setup)
        vDSP.add(self.real, real, result: &self.real)
        vDSP.add(self.imaginary, imaginary, result: &self.imaginary)
        segmentCount += 1
    }

    /// The delay, in samples from 0 up to `longest`, by which the microphone follows the
    /// reference over the whole segments added and `partial`, the microphone's samples after
    /// them (shorter than `span`) with the reference's from `longest` before them; `nil` when
    /// there is nothing to find, as when either signal is silent throughout.
    func delay(partialMicrophone: ArraySlice<Float>, partialReference: ArraySlice<Float>) -> Int? {
        var real = self.real
        var imaginary = self.imaginary
        if !partialMicrophone.isEmpty {
            let partial = Self.crossSpectrum(microphone: partialMicrophone, reference: partialReference, setup: setup)
            vDSP.add(real, partial.real, result: &real)
            vDSP.add(imaginary, partial.imaginary, result: &imaginary)
        }
        guard vDSP.maximumMagnitude(real) > 0 || vDSP.maximumMagnitude(imaginary) > 0 else { return nil }
        // The phase transform: every frequency weighs the same. The first real and imaginary
        // parts are the bins at 0 and at half the rate, both real.
        real[0] = real[0] == 0 ? 0 : real[0] / abs(real[0])
        imaginary[0] = imaginary[0] == 0 ? 0 : imaginary[0] / abs(imaginary[0])
        for bin in 1..<real.count {
            let magnitude = (real[bin] * real[bin] + imaginary[bin] * imaginary[bin]).squareRoot()
            guard magnitude > 0 else { continue }
            real[bin] /= magnitude
            imaginary[bin] /= magnitude
        }
        let values = Self.inverse(real: &real, imaginary: &imaginary, setup: setup)
        // c[k] = sum over t of microphone[t] reference[t + k], the reference starting `longest`
        // before the microphone: a delay d, where microphone[t] = reference[t - d], is largest
        // at k = longest - d.
        var best = 1
        for k in 1...Self.longest where abs(values[k]) > abs(values[best]) { best = k }
        return Self.longest - best
    }

    /// The delay over the whole of two lined-up signals.
    static func delay(of microphone: [Float], behind reference: [Float]) -> Int? {
        let count = min(microphone.count, reference.count)
        var estimate = EchoDelay()
        while (estimate.segmentCount + 1) * span <= count {
            let start = estimate.segmentCount * span
            estimate.addSegment(microphone: microphone[start..<(start + span)], reference: reference[max(0, start - longest)..<(start + span)])
        }
        let start = estimate.segmentCount * span
        return estimate.delay(partialMicrophone: microphone[start..<count], partialReference: reference[max(0, start - longest)..<count])
    }

    // MARK: Transforms

    /// The conjugate of the microphone's spectrum times the reference's, for one segment. The
    /// reference ends with the microphone and is up to `longest` samples longer.
    private static func crossSpectrum(
        microphone: ArraySlice<Float>, reference: ArraySlice<Float>, setup: vDSP.FFT<DSPSplitComplex>
    ) -> (real: [Float], imaginary: [Float]) {
        precondition(reference.count >= microphone.count && reference.count <= microphone.count + longest)
        var samples = [Float](repeating: 0, count: segmentLength)
        samples.replaceSubrange(0..<microphone.count, with: microphone)
        let (mr, mi) = transform(samples, setup: setup)
        samples = [Float](repeating: 0, count: segmentLength)
        // Placed so that its last sample lines up with the microphone's: a reference that
        // starts after the recording's start has zeros before it.
        let first = longest - (reference.count - microphone.count)
        samples.replaceSubrange(first..<(first + reference.count), with: reference)
        let (rr, ri) = transform(samples, setup: setup)
        var real = [Float](repeating: 0, count: segmentLength / 2)
        var imaginary = real
        real[0] = mr[0] * rr[0]
        imaginary[0] = mi[0] * ri[0]
        for bin in 1..<real.count {
            real[bin] = mr[bin] * rr[bin] + mi[bin] * ri[bin]
            imaginary[bin] = mr[bin] * ri[bin] - mi[bin] * rr[bin]
        }
        return (real, imaginary)
    }

    private static func transform(_ samples: [Float], setup: vDSP.FFT<DSPSplitComplex>) -> (real: [Float], imaginary: [Float]) {
        let half = samples.count / 2
        var real = [Float](repeating: 0, count: half)
        var imaginary = real
        real.withUnsafeMutableBufferPointer { real in
            imaginary.withUnsafeMutableBufferPointer { imaginary in
                var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                samples.withUnsafeBufferPointer { samples in
                    samples.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                setup.forward(input: split, output: &split)
            }
        }
        return (real, imaginary)
    }

    /// The signal of a packed spectrum, unscaled: only where its largest value is matters.
    private static func inverse(real: inout [Float], imaginary: inout [Float], setup: vDSP.FFT<DSPSplitComplex>) -> [Float] {
        let half = real.count
        var samples = [Float](repeating: 0, count: 2 * half)
        real.withUnsafeMutableBufferPointer { real in
            imaginary.withUnsafeMutableBufferPointer { imaginary in
                var split = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                setup.inverse(input: split, output: &split)
                samples.withUnsafeMutableBufferPointer { samples in
                    samples.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half))
                    }
                }
            }
        }
        return samples
    }
}
