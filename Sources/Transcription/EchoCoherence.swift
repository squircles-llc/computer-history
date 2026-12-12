import Accelerate

/// Whether the microphone heard a reference at all, as through speakers, and not only sound of
/// its own while the reference played, as with headphones: a test of whether the phase of the
/// microphone against the reference, at the delay of the echo (`EchoDelay`), keeps to one value
/// from one moment to the next, as it does through a fixed path from the speakers.
///
/// The signals are cut into Hann-windowed segments of `BlockFFT.length` samples, one after
/// another. At each tested frequency, the phase difference of each segment in which both hold
/// sound at that frequency (within `range` of the segment's loudest) is a unit vector, so that
/// a loud moment counts no more than a quiet one. Where the microphone did not hear the
/// reference, those vectors point every way alike, whatever the two signals are and whenever
/// each holds sound; the Rayleigh test asks whether their mean points one way (Zar,
/// "Biostatistical Analysis", 1999, 27.1, with the approximation of its probability by Greenwood
/// and Durand, 1955, close for as few as `leastSegments` vectors), and Fisher's method joins the
/// frequencies' probabilities into one (Fisher, "Statistical Methods for Research Workers", 1925,
/// 21.1). The test asks only about the segments in which both hold sound, so sound that starts
/// and stops in both at once, as two people who take turns talking, is no evidence of an echo.
/// The frequencies tested are two apart: neighbours under one Hann window share a part of their
/// sound, which would count it twice.
///
/// A delay found on the samples that are tested is the one at which they line up best, by
/// chance as well, which the test does not allow for. So the data are split (Cox, "A note on
/// data-splitting for the evaluation of significance levels", 1975), by frequency, which keeps
/// the whole stretch for each part: the band is cut into strips of `stripWidth`, taken in turn
/// by two parts, and each part is tested at the delay found over the other, at its frequencies
/// that lie a main lobe of the window inside its strips; the sound of one strip does not tell
/// what chance lined up in another. The microphone heard the reference when either part passes
/// at `level`.
nonisolated enum EchoCoherence {
    /// The level of each part's test: 0.5 %, so 1 % for the two.
    static let level = 0.005
    /// The fewest segments a frequency is tested over: below it the test could not pass, and
    /// the probability's approximation is not close.
    static let leastSegments = 10
    /// How far below a segment's loudest frequency a frequency still counts: 40 dB, past the
    /// sidelobes next to a steady tone under the Hann window (the first is 31 dB down), so that
    /// two signals share a frequency only where both hold sound at it, not where each has only
    /// the leakage of a tone of its own.
    static let range: Float = 0.01
    /// The width of the strips of the band that the two parts take in turn: 500 Hz, 16
    /// frequencies of a segment, of which the 12 a main lobe inside are tested.
    static let stripWidth = 500.0

    /// The delay at which `microphone` holds `reference`, heard through a path of its own, or
    /// nil when it did not hear it; the two are lined-up stretches of the same length.
    static func heardDelay(_ microphone: ArraySlice<Float>, reference: ArraySlice<Float>) -> Int? {
        for part in 0..<2 {
            guard let delay = EchoDelay.delay(of: microphone, behind: reference, keeping: { Self.part(of: $0) != part }) else { continue }
            if holdsPhase(microphone, reference: reference, delay: delay, part: part) { return delay }
        }
        return nil
    }

    /// The part a frequency of the band is in, 0 or 1.
    private static func part(of frequency: Double) -> Int {
        Int((frequency - EchoDelay.band.lowerBound) / stripWidth) % 2
    }

    /// Whether `microphone` holds `reference`'s phase `delay` samples later, at the frequencies
    /// of `part`.
    private static func holdsPhase(_ microphone: ArraySlice<Float>, reference: ArraySlice<Float>, delay: Int, part: Int) -> Bool {
        let length = BlockFFT.length
        let count = min(microphone.count, reference.count)
        guard delay >= 0 else { return false }
        let segmentCount = max(0, count - delay) / length
        guard segmentCount >= leastSegments else { return false }
        let binWidth = Double(SoundTrack.sampleRate) / Double(length)
        // The Hann window's main lobe is two frequencies to each side.
        let lobe = 2 * binWidth
        let bins = stride(from: 1, to: length / 2, by: 2).filter { bin in
            let frequency = Double(bin) * binWidth
            return EchoDelay.band.contains(frequency - lobe) && EchoDelay.band.contains(frequency + lobe)
                && Self.part(of: frequency - lobe) == part && Self.part(of: frequency + lobe) == part
        }
        let binCount = bins.count
        guard binCount > 0 else { return false }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: length, isHalfWindow: false)
        let fft = BlockFFT()
        var spectra = BlockFFT.Spectra(count: 1)
        var magnitudes = [Float](repeating: 0, count: binCount)
        // A segment's phases at the bins, as unit vectors, where it holds sound within `range`
        // of its loudest frequency; nil where it does not.
        func phases(of samples: ArraySlice<Float>) -> [DSPComplex?] {
            guard vDSP.maximumMagnitude(samples) > 0 else { return [DSPComplex?](repeating: nil, count: binCount) }
            fft.forward(vDSP.multiply(window, samples)[...], into: &spectra, at: 0)
            for (offset, bin) in bins.enumerated() {
                let x = spectra.real[bin], y = spectra.imaginary[bin]
                magnitudes[offset] = (x * x + y * y).squareRoot()
            }
            let floor = vDSP.maximum(magnitudes) * range
            return bins.enumerated().map { offset, bin in
                guard magnitudes[offset] > 0, magnitudes[offset] >= floor else { return nil }
                return DSPComplex(real: spectra.real[bin] / magnitudes[offset], imag: spectra.imaginary[bin] / magnitudes[offset])
            }
        }
        // For each bin, the sum of the reference's phase conjugated times the microphone's, and
        // the segments that both hold sound in.
        var sums = [(real: Double, imaginary: Double, count: Int)](repeating: (0, 0, 0), count: binCount)
        for segment in 0..<segmentCount {
            let microphoneStart = microphone.startIndex + segment * length + delay
            let referenceStart = reference.startIndex + segment * length
            let heard = phases(of: microphone[microphoneStart..<(microphoneStart + length)])
            let played = phases(of: reference[referenceStart..<(referenceStart + length)])
            for offset in 0..<binCount {
                guard let m = heard[offset], let r = played[offset] else { continue }
                sums[offset].real += Double(r.real * m.real + r.imag * m.imag)
                sums[offset].imaginary += Double(r.real * m.imag - r.imag * m.real)
                sums[offset].count += 1
            }
        }
        // Fisher's statistic, half of it: the sum of -ln p over the bins tested, which is a sum
        // of as many exponential variables when the microphone did not hear the reference.
        var halfStatistic = 0.0
        var tested = 0
        for sum in sums where sum.count >= leastSegments {
            let n = Double(sum.count)
            let resultant = sum.real * sum.real + sum.imaginary * sum.imaginary
            // Greenwood and Durand's approximation, as a logarithm, and at most 0.
            let logP = min(0, (1 + 4 * n + 4 * (n * n - resultant)).squareRoot() - (1 + 2 * n))
            halfStatistic -= logP
            tested += 1
        }
        guard tested > 0 else { return false }
        return logGammaTail(shape: tested, at: halfStatistic) < log(level)
    }

    /// The logarithm of the chance that a sum of `shape` independent exponential variables of
    /// mean 1 is `x` or more: e^-x · Σ x^j / j!, j below `shape`, summed in logarithms.
    static func logGammaTail(shape: Int, at x: Double) -> Double {
        guard x > 0 else { return 0 }
        var term = 0.0
        var largest = 0.0
        var terms = [0.0]
        for j in stride(from: 1, to: shape, by: 1) {
            term += log(x) - log(Double(j))
            terms.append(term)
            largest = max(largest, term)
        }
        let sum = terms.reduce(0) { $0 + exp($1 - largest) }
        return min(0, -x + largest + log(sum))
    }
}
