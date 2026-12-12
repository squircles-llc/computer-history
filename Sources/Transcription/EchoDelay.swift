import Accelerate

/// Finds how much later the microphone hears what the Mac plays, over a stretch of recent
/// sound, with the generalized cross-correlation with phase transform (GCC-PHAT; Knapp and
/// Carter, "The Generalized Correlation Method for Estimation of Time Delay", 1976).
///
/// The cross-power spectrum of the two signals is estimated by Welch's method: Hann-windowed
/// segments of `segmentLength` samples, each half over the one before, the last one ending at
/// the stretch's end, and only those in which the Mac played sound. The sum is weighted by the
/// inverse of its magnitude (the phase transform), over `band`, and the delay is where the
/// correlation that follows is largest, from 0 to `longest`. The window keeps the edges of a
/// segment from correlating with each other, which a cut without one does at every lag; and a
/// stretch of recent sound, not the recording from its start, follows a change of output
/// device in a long recording.
///
/// The delay is always the best that the stretch gives. Whether the microphone heard the Mac
/// at all is not decided here: a weak echo, such as earphones leak, has a true and steady delay
/// too, and is no harm if the transcriber does not hear it (`EchoInTranscript`).
nonisolated enum EchoDelay {
    /// The longest delay looked for: 3 seconds, more than a speaker that buffers (AirPlay
    /// speakers buffer about 2 s) adds.
    static let longest = 3 * SoundTrack.sampleRate
    /// The points of one segment: 2^17, 8.2 seconds, so that an echo up to `longest` late falls
    /// mostly within the segment it was played in.
    static let segmentLength = 1 << 17
    /// The frequencies looked at, in hertz: wideband speech's band (ITU-T G.722 carries 50 Hz to
    /// 7 kHz), less its lowest part, where a room's rumble and mains hum are, which no echo
    /// path carries.
    static let band = 100.0...7_000.0

    /// The transform of a segment. Made once: making it takes longer than a transform. A
    /// setup is only read once made, and vDSP lets threads share it.
    private nonisolated(unsafe) static let setup: vDSP.FFT<DSPSplitComplex> = {
        guard let setup = vDSP.FFT(log2n: vDSP_Length(segmentLength.trailingZeroBitCount), radix: .radix2, ofType: DSPSplitComplex.self) else {
            preconditionFailure("vDSP has no FFT of \(segmentLength) points")
        }
        return setup
    }()
    private static let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: segmentLength, isHalfWindow: false)

    /// The delay, in samples from 0 to `longest`, by which `microphone` follows `reference`, two
    /// lined-up stretches of the same length; `nil` when there is nothing to find, as when the
    /// Mac played nothing in the stretch or the microphone heard nothing.
    /// - Parameter keeping: Which frequencies of `band`, in hertz, are looked at; all of them
    ///   unless it says otherwise.
    static func delay(of microphone: ArraySlice<Float>, behind reference: ArraySlice<Float>, keeping: (Double) -> Bool = { _ in true }) -> Int? {
        let count = min(microphone.count, reference.count)
        guard count > 0 else { return nil }
        let microphone = microphone.prefix(count)
        let reference = reference.prefix(count)
        var starts = Array(stride(from: 0, through: max(count - segmentLength, 0), by: segmentLength / 2))
        if let last = starts.last, last + segmentLength < count { starts.append(count - segmentLength) }
        let half = segmentLength / 2
        var real = [Float](repeating: 0, count: half)
        var imaginary = real
        for start in starts {
            let end = min(start + segmentLength, count)
            let referencePart = reference[(reference.startIndex + start)..<(reference.startIndex + end)]
            guard vDSP.maximumMagnitude(referencePart) > 0 else { continue }
            let (mr, mi) = transform(microphone[(microphone.startIndex + start)..<(microphone.startIndex + end)])
            let (rr, ri) = transform(referencePart)
            // The conjugate of the reference's spectrum times the microphone's. The first real
            // and imaginary parts are the bins at 0 and at half the rate, both real.
            real[0] += rr[0] * mr[0]
            imaginary[0] += ri[0] * mi[0]
            for bin in 1..<half {
                real[bin] += rr[bin] * mr[bin] + ri[bin] * mi[bin]
                imaginary[bin] += rr[bin] * mi[bin] - ri[bin] * mr[bin]
            }
        }
        // The phase transform over the band: each frequency in it weighs the same.
        let binWidth = Double(SoundTrack.sampleRate) / Double(segmentLength)
        let lowest = Int((band.lowerBound / binWidth).rounded(.up))
        let highest = min(Int(band.upperBound / binWidth), half - 1)
        var weighted = false
        real[0] = 0
        imaginary[0] = 0
        for bin in 1..<half {
            let magnitude = (real[bin] * real[bin] + imaginary[bin] * imaginary[bin]).squareRoot()
            if bin >= lowest, bin <= highest, magnitude > 0, keeping(Double(bin) * binWidth) {
                real[bin] /= magnitude
                imaginary[bin] /= magnitude
                weighted = true
            } else {
                real[bin] = 0
                imaginary[bin] = 0
            }
        }
        guard weighted else { return nil }
        let values = inverse(real: &real, imaginary: &imaginary)
        // values[k] = sum over t of microphone[t + k] reference[t]: a delay d, where
        // microphone[t] = reference[t - d], is largest at k = d.
        var best = 0
        for k in 1...longest where abs(values[k]) > abs(values[best]) { best = k }
        return best
    }

    // MARK: Transforms

    /// The spectrum of a segment, windowed, in vDSP's packed form; a shorter segment is padded
    /// with silence.
    private static func transform(_ part: ArraySlice<Float>) -> (real: [Float], imaginary: [Float]) {
        var samples = [Float](repeating: 0, count: segmentLength)
        samples.replaceSubrange(0..<part.count, with: part)
        vDSP.multiply(samples, window, result: &samples)
        let half = segmentLength / 2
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
    private static func inverse(real: inout [Float], imaginary: inout [Float]) -> [Float] {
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
