import Accelerate

/// Makes sound pass faster or slower, forward or backward, without changing its pitch:
/// waveform similarity overlap-add (WSOLA; Verhelst and Roelands, ICASSP 1993).
///
/// The output is made of frames of the source, each faded in and out by a Hann window and
/// laid half a frame after the one before, so that the windows add up to one. How fast the
/// source passes is decided only by where the frames are taken from: the caller names a
/// place for each frame, and the frame is taken from the place within `tolerance` of it
/// where the source is most like what would have followed the frame before (the highest
/// normalized cross-correlation, one of the paper's measures of similarity). So the
/// periods of a voice or a tone go on unbroken across the joins, and the pitch stays.
///
/// A frame asked for at exactly the place that follows the frame before is taken there:
/// sound that passes at its own speed comes out as it went in. A frame asked for far from
/// the last is a jump; the windows cross-fade it. Backward, the source is read from its
/// end to its start, as a tape played backward.
nonisolated struct TimeStretcher {
    /// The samples each call gives: half a frame.
    let hop: Int
    /// The length of a frame, in samples.
    let frameLength: Int
    /// How far from the place asked for a frame may be taken, in samples.
    let tolerance: Int

    private let window: [Float]
    /// The second half of the last frame, faded out, which the next frame is added to.
    private var tail: [Float]
    /// The last frame's first sample in the source and its direction, from which follows
    /// where the frame after it would be in sound that goes on unchanged.
    private var last: (start: Int, direction: Int)?

    /// The source's samples from `start`, `count` of them, in the source's own order; zeros
    /// where it holds nothing.
    typealias Source = (_ start: Int, _ count: Int) -> [Float]

    /// The classical values of the method for speech, at the rate given: frames of 20 ms,
    /// laid 10 ms apart, each taken within 5 ms of its place. A frame holds two periods of
    /// a low voice, and a frame is never taken far from its place, so speech that passes
    /// fast keeps its sounds in their order. With the values used for music (46 ms frames
    /// within 23 ms of their place) more of the words of fast speech are lost.
    init(sampleRate: Int) {
        self.init(hop: sampleRate / 100, tolerance: sampleRate / 200)
    }

    init(hop: Int, tolerance: Int) {
        self.hop = hop
        frameLength = 2 * hop
        self.tolerance = tolerance
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: 2 * hop, isHalfWindow: false)
        tail = [Float](repeating: 0, count: hop)
    }

    /// Where the frame after the last one starts when the sound goes on at its own speed
    /// in the last frame's direction; `nil` when no frame is sounding.
    var continuation: Int? {
        last.map { $0.start + $0.direction * hop }
    }

    /// The first sample of the last frame as it was taken, which can differ from the place
    /// asked for by the tolerance.
    var position: Int? { last?.start }

    /// The next `hop` samples of output.
    /// - Parameters:
    ///   - position: Where in the source the next frame is wanted, or `nil` for no frame:
    ///     the last one fades out and silence follows.
    ///   - direction: 1 to read the source forward, −1 to read it backward from `position`.
    mutating func next(at position: Int?, direction: Int = 1, from source: Source) -> [Float] {
        guard let position else {
            defer {
                tail = [Float](repeating: 0, count: hop)
                last = nil
            }
            return tail
        }
        let start: Int
        if let last, last.direction == direction {
            let natural = last.start + direction * hop
            // The place asked for is the natural one: nothing is more like it than itself.
            start = position == natural ? natural : mostSimilar(to: natural, near: position, direction: direction, in: source)
        } else {
            // Nothing sounds, or the direction turned: there is nothing to go on from.
            start = position
        }
        var frame = read(from: start, count: frameLength, direction: direction, in: source)
        vDSP.multiply(frame, window, result: &frame)
        let output = vDSP.add(tail, frame[..<hop])
        tail = Array(frame[hop...])
        last = (start, direction)
        return output
    }

    /// `count` samples in the order they are played: from `start` on, or backward from it.
    private func read(from start: Int, count: Int, direction: Int, in source: Source) -> [Float] {
        direction > 0 ? source(start, count) : source(start - count + 1, count).reversed()
    }

    /// The start within `tolerance` of `target` of the frame most like the one at `natural`.
    private func mostSimilar(to natural: Int, near target: Int, direction: Int, in source: Source) -> Int {
        let template = read(from: natural, count: frameLength, direction: direction, in: source)
        let templateEnergy = vDSP.sumOfSquares(template)
        guard templateEnergy > 0 else { return target }
        let candidates = 2 * tolerance + 1
        // The frames that start from `tolerance` before the target to `tolerance` after it,
        // in playing order, lie in one stretch of the source.
        let region = read(from: target - direction * tolerance, count: frameLength + 2 * tolerance, direction: direction, in: source)
        var products = [Float](repeating: 0, count: candidates)
        vDSP_conv(region, 1, template, 1, &products, 1, vDSP_Length(candidates), vDSP_Length(frameLength))
        // Each candidate's energy, from a running sum of the squares.
        let squares = vDSP.square(region)
        var energy = vDSP.sum(squares[..<frameLength])
        var best = tolerance
        var bestScore = -Float.infinity
        for index in 0..<candidates {
            if index > 0 { energy += squares[index + frameLength - 1] - squares[index - 1] }
            let score = energy > 1e-12 ? products[index] / (energy * templateEnergy).squareRoot() : 0
            // Among equals, the one nearest the place asked for.
            if score > bestScore || (score == bestScore && abs(index - tolerance) < abs(best - tolerance)) {
                bestScore = score
                best = index
            }
        }
        // The natural place is like itself to within rounding; where it can be had, a
        // frame that only seems as like does not take its place.
        let naturalIndex = direction * (natural - target) + tolerance
        if naturalIndex >= 0, naturalIndex < candidates, bestScore < 1 + 1e-4, best != naturalIndex {
            let naturalEnergy = vDSP.sum(squares[naturalIndex..<(naturalIndex + frameLength)])
            if naturalEnergy > 1e-12, products[naturalIndex] / (naturalEnergy * templateEnergy).squareRoot() >= bestScore - 1e-4 {
                best = naturalIndex
            }
        }
        return target + direction * (best - tolerance)
    }
}
