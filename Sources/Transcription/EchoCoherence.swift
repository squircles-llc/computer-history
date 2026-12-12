import Accelerate

/// Whether the microphone heard a reference at all, as through speakers, and not only sound of
/// its own while the reference played, as with headphones: a test of whether the phase of the
/// microphone against the reference, at the delay of the echo (`EchoDelay`), keeps to one value
/// from one moment to the next, as it does through a fixed path from the speakers.
///
/// The signals are cut into Hann-windowed segments of `BlockFFT.length` samples, one after
/// another. For each frequency in `EchoDelay.band`, the phase difference of each segment in
/// which both hold sound at that frequency (within `range` of the segment's loudest) is a unit
/// vector, so that a loud moment counts no more than a quiet one, and the statistic is the sum
/// over the frequencies of K·R², R being the length of their mean over K segments: the
/// phase-locking value (Lachaux and others, "Measuring phase synchrony in brain signals",
/// 1999), as the Rayleigh test weighs it.
///
/// What the statistic would be by chance is not taken from a distribution, whose assumptions
/// neighbouring frequencies under one window and a steady tone both break; it is measured on
/// surrogates (Theiler and others, "Testing for nonlinearity in time series: the method of
/// surrogate data", 1992): the same statistic with the microphone's segments moved later by
/// whole segments against the same reference segments, from `leastShift` on, one segment more
/// for each surrogate. Each signal keeps all of its own structure, over time and frequency;
/// only their lining up is broken. A part passes when its statistic is larger than that of
/// every one of `surrogates` surrogates.
///
/// A delay found on the samples that are tested is the one at which they line up best, by
/// chance as well, which the surrogates do not share. So the data are split (Cox, "A note on
/// data-splitting for the evaluation of significance levels", 1975), by frequency, which keeps
/// the whole stretch for each part: the band is cut into strips of `stripWidth`, taken in turn
/// by two parts, and each part is tested at the delay found over the other, at its frequencies
/// that lie a main lobe of the window inside its strips; the sound of one strip does not tell
/// what chance lined up in another. The microphone heard the reference when either part
/// passes, which a microphone that did not hear it does by chance at most twice in
/// `surrogates + 1` times. A stretch too short to hold the moves and twice `leastShift` of
/// segments besides is not tested, and is taken as not heard.
nonisolated enum EchoCoherence {
    /// The surrogates a part's statistic is ranked against: 199, a level of 0.5 % for each part
    /// and 1 % for the two.
    static let surrogates = 199
    /// The least move of a surrogate: 0.5 s, longer than the part of a room's echo that keeps
    /// its phase, so that no surrogate lines up a sound with its own echo.
    static let leastShift = SoundTrack.sampleRate / 2
    /// How far below a segment's loudest frequency a frequency still counts: 40 dB, past the
    /// sidelobes next to a steady tone under the Hann window (the first is 31 dB down), so that
    /// two signals share a frequency only where both hold sound at it, not where each has only
    /// the leakage of a tone of its own.
    static let range: Float = 0.01

    /// The width of the strips of the band that the two parts take in turn: 500 Hz, 16
    /// frequencies of a segment, of which the 12 a main lobe inside are tested.
    static let stripWidth = 500.0

    /// Whether `microphone` holds `reference`, heard through a path of its own; the two are
    /// lined-up stretches of the same length.
    static func isHeard(_ microphone: ArraySlice<Float>, reference: ArraySlice<Float>) -> Bool {
        (0..<2).contains { part in
            EchoDelay.delay(of: microphone, behind: reference, keeping: { Self.part(of: $0) != part })
                .map { holdsPhase(microphone, reference: reference, delay: $0, part: part) } ?? false
        }
    }

    /// The part a frequency of the band is in, 0 or 1.
    private static func part(of frequency: Double) -> Int {
        Int((frequency - EchoDelay.band.lowerBound) / stripWidth) % 2
    }

    /// Whether `microphone` holds `reference`'s phase `delay` samples later, at the frequencies
    /// of `part`, against the surrogates.
    private static func holdsPhase(_ microphone: ArraySlice<Float>, reference: ArraySlice<Float>, delay: Int, part: Int) -> Bool {
        let length = BlockFFT.length
        let count = min(microphone.count, reference.count)
        guard delay >= 0 else { return false }
        let segmentCount = max(0, count - delay) / length
        let least = segments(in: leastShift)
        // Every pairing looks at the same reference segments, the first `pairs`, so that each
        // is the sum of as many vectors.
        let longest = least + surrogates - 1
        let pairs = segmentCount - longest
        guard pairs >= 2 * least else { return false }
        let half = length / 2
        let binWidth = Double(SoundTrack.sampleRate) / Double(length)
        // The Hann window's main lobe is two frequencies to each side.
        let lobe = 2 * binWidth
        let bins = (1..<half).filter { bin in
            let frequency = Double(bin) * binWidth
            return EchoDelay.band.contains(frequency - lobe) && EchoDelay.band.contains(frequency + lobe)
                && Self.part(of: frequency - lobe) == part && Self.part(of: frequency + lobe) == part
        }
        let binCount = bins.count
        guard binCount > 0 else { return false }
        // Each segment's phases over the band, as unit vectors, and 1 where it has one: where
        // the segment holds sound within `range` of its loudest frequency.
        var microphoneReal = [Float](repeating: 0, count: segmentCount * binCount), microphoneImaginary = microphoneReal
        var referenceReal = microphoneReal, referenceImaginary = microphoneReal
        var microphoneHolds = microphoneReal, referenceHolds = microphoneReal
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: length, isHalfWindow: false)
        let fft = BlockFFT()
        var spectra = BlockFFT.Spectra(count: 1)
        var magnitudes = [Float](repeating: 0, count: binCount)
        func phases(of part: ArraySlice<Float>, into real: inout [Float], _ imaginary: inout [Float], _ holds: inout [Float], at segment: Int) {
            guard vDSP.maximumMagnitude(part) > 0 else { return }
            fft.forward(vDSP.multiply(window, part)[...], into: &spectra, at: 0)
            for (offset, bin) in bins.enumerated() {
                let x = spectra.real[bin], y = spectra.imaginary[bin]
                magnitudes[offset] = (x * x + y * y).squareRoot()
            }
            let floor = vDSP.maximum(magnitudes) * range
            for (offset, bin) in bins.enumerated() where magnitudes[offset] > 0 && magnitudes[offset] >= floor {
                real[segment * binCount + offset] = spectra.real[bin] / magnitudes[offset]
                imaginary[segment * binCount + offset] = spectra.imaginary[bin] / magnitudes[offset]
                holds[segment * binCount + offset] = 1
            }
        }
        for segment in 0..<segmentCount {
            let microphoneStart = microphone.startIndex + segment * length + delay
            let referenceStart = reference.startIndex + segment * length
            phases(of: microphone[microphoneStart..<(microphoneStart + length)], into: &microphoneReal, &microphoneImaginary, &microphoneHolds, at: segment)
            if segment < pairs {
                phases(of: reference[referenceStart..<(referenceStart + length)], into: &referenceReal, &referenceImaginary, &referenceHolds, at: segment)
            }
        }
        // The statistic with the microphone's segments moved later by `shift`: the sum over the
        // frequencies of K·R² = |sum|² / K, K counting the segments where both hold sound there.
        func statistic(shift: Int) -> Float {
            var sumReal = [Float](repeating: 0, count: binCount), sumImaginary = sumReal, counts = sumReal
            referenceReal.withUnsafeMutableBufferPointer { rr in
                referenceImaginary.withUnsafeMutableBufferPointer { ri in
                    microphoneReal.withUnsafeMutableBufferPointer { mr in
                        microphoneImaginary.withUnsafeMutableBufferPointer { mi in
                            sumReal.withUnsafeMutableBufferPointer { sr in
                                sumImaginary.withUnsafeMutableBufferPointer { si in
                                    var total = DSPSplitComplex(realp: sr.baseAddress!, imagp: si.baseAddress!)
                                    for segment in 0..<pairs {
                                        let moved = segment + shift
                                        var reference = DSPSplitComplex(realp: rr.baseAddress! + segment * binCount, imagp: ri.baseAddress! + segment * binCount)
                                        var microphone = DSPSplitComplex(realp: mr.baseAddress! + moved * binCount, imagp: mi.baseAddress! + moved * binCount)
                                        // The conjugate of the reference's phase times the microphone's, added up.
                                        vDSP_zvcma(&reference, 1, &microphone, 1, &total, 1, &total, 1, vDSP_Length(binCount))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            referenceHolds.withUnsafeBufferPointer { reference in
                microphoneHolds.withUnsafeBufferPointer { microphone in
                    counts.withUnsafeMutableBufferPointer { counts in
                        for segment in 0..<pairs {
                            let moved = segment + shift
                            vDSP_vma(reference.baseAddress! + segment * binCount, 1, microphone.baseAddress! + moved * binCount, 1, counts.baseAddress!, 1, counts.baseAddress!, 1, vDSP_Length(binCount))
                        }
                    }
                }
            }
            var total: Float = 0
            for bin in 0..<binCount where counts[bin] > 0 {
                total += (sumReal[bin] * sumReal[bin] + sumImaginary[bin] * sumImaginary[bin]) / counts[bin]
            }
            return total
        }
        let lined = statistic(shift: 0)
        guard lined > 0 else { return false }
        for shift in least...longest where statistic(shift: shift) >= lined { return false }
        return true
    }

    /// The whole segments that `samples` fill, at least one.
    private static func segments(in samples: Int) -> Int {
        max(1, (samples + BlockFFT.length - 1) / BlockFFT.length)
    }
}
