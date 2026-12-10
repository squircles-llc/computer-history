import Accelerate

/// The discrete Fourier transform of real blocks of `length` samples and its inverse, with
/// vDSP, scaled as NumPy's `rfft` and `irfft` are: the forward transform is the plain sum, and
/// the inverse divides by the length.
nonisolated final class BlockFFT {
    static let length = DTLNEchoCanceller.blockLength

    /// The spectra of blocks in vDSP's packed form. For each block there are `length / 2` real
    /// and imaginary parts: the first real part is the bin at 0 Hz, the first imaginary part the
    /// bin at half the sample rate, and every value is twice the transform's.
    struct Spectra {
        private(set) var real: [Float]
        private(set) var imaginary: [Float]

        init(count: Int) {
            real = [Float](repeating: 0, count: count * BlockFFT.length / 2)
            imaginary = real
        }

        /// The magnitude of each of the `length / 2 + 1` bins of a block, written at `offset`.
        func magnitudes(at block: Int, into output: UnsafeMutableBufferPointer<Float>, at offset: Int) {
            let half = BlockFFT.length / 2
            let start = block * half
            output[offset] = abs(real[start]) / 2
            output[offset + half] = abs(imaginary[start]) / 2
            for bin in 1..<half {
                let re = real[start + bin]
                let im = imaginary[start + bin]
                output[offset + bin] = (re * re + im * im).squareRoot() / 2
            }
        }

        /// Multiplies each of the `length / 2 + 1` bins of a block by a factor.
        mutating func multiply(at block: Int, by factors: UnsafeBufferPointer<Float>) {
            let half = BlockFFT.length / 2
            let start = block * half
            real[start] *= factors[0]
            imaginary[start] *= factors[half]
            for bin in 1..<half {
                real[start + bin] *= factors[bin]
                imaginary[start + bin] *= factors[bin]
            }
        }

        fileprivate mutating func withSplit<Result>(at block: Int, _ body: (inout DSPSplitComplex) -> Result) -> Result {
            let start = block * BlockFFT.length / 2
            return real.withUnsafeMutableBufferPointer { real in
                imaginary.withUnsafeMutableBufferPointer { imaginary in
                    var split = DSPSplitComplex(realp: real.baseAddress! + start, imagp: imaginary.baseAddress! + start)
                    return body(&split)
                }
            }
        }
    }

    private let setup: vDSP.FFT<DSPSplitComplex>

    init() {
        guard let setup = vDSP.FFT(log2n: vDSP_Length(Self.length.trailingZeroBitCount), radix: .radix2, ofType: DSPSplitComplex.self) else {
            preconditionFailure("vDSP has no FFT of \(Self.length) points")
        }
        self.setup = setup
    }

    /// Writes the spectrum of `block`, `length` samples, as block `index` of `spectra`.
    func forward(_ block: ArraySlice<Float>, into spectra: inout Spectra, at index: Int) {
        precondition(block.count == Self.length)
        spectra.withSplit(at: index) { split in
            block.withUnsafeBufferPointer { samples in
                samples.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.length / 2) {
                    vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.length / 2))
                }
            }
            setup.forward(input: split, output: &split)
        }
    }

    /// Writes the block whose spectrum is block `index` of `spectra` into `output`, `length`
    /// samples. The spectrum is used up.
    func inverse(_ spectra: inout Spectra, at index: Int, into output: UnsafeMutableBufferPointer<Float>) {
        precondition(output.count == Self.length)
        spectra.withSplit(at: index) { split in
            setup.inverse(input: split, output: &split)
            output.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.length / 2) {
                vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(Self.length / 2))
            }
        }
        // The packed values are twice the transform's, and vDSP's inverse does not divide by
        // the length.
        var output = output
        vDSP.multiply(1 / Float(2 * Self.length), UnsafeBufferPointer(output), result: &output)
    }
}
