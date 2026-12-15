import Accelerate

/// Cheap signal checks run on a finished recording before it reaches the
/// model: repair samples a broken driver or file can produce, and trim the
/// silence around the speech so the model is not asked to transcribe noise
/// (where Whisper tends to invent "Thank you." and similar).
public enum Speech {
    public static let rate = 16_000
    static let frame = 160 // 10 ms

    /// The quietest moment in the last `within` samples of `s`: the middle
    /// of the 30 ms stretch with the least energy, which in running speech
    /// falls between words. Where a chunk is cut when there is no pause.
    public static func quietestPoint(_ s: UnsafeBufferPointer<Float>, within: Int) -> Int {
        let start = max(0, s.count - within)
        let frames = (s.count - start) / frame
        guard frames >= 1, let base = s.baseAddress else { return s.count }
        var energy = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            var ms: Float = 0
            vDSP_measqv(base + start + i * frame, 1, &ms, vDSP_Length(frame))
            energy[i] = ms
        }
        let span = min(3, frames)
        var best = 0
        var bestSum = Float.infinity
        var sum = energy[0..<span].reduce(0, +)
        for i in 0...(frames - span) {
            if i > 0 { sum += energy[i + span - 1] - energy[i - 1] }
            // Ties go to the later point, so the chunk is as long as it can be.
            if sum <= bestSum { bestSum = sum; best = i }
        }
        return start + best * frame + span * frame / 2
    }

    /// Where to cut a chunk that is followed by more speech: the middle of
    /// the longest pause in the last `within` samples, so neither side loses
    /// the edge of a word, or the quietest point when there is no pause.
    public static func bestCut(_ s: UnsafeBufferPointer<Float>, within: Int) -> Int {
        let start = max(0, s.count - within)
        let frames = (s.count - start) / frame
        guard frames >= 1, let base = s.baseAddress else { return s.count }
        var rms = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            vDSP_rmsqv(base + start + i * frame, 1, &rms[i], vDSP_Length(frame))
        }
        let sorted = rms.sorted()
        let floor = sorted[frames / 10]
        let loud = sorted[min(frames - 1, frames * 95 / 100)]
        // Clearly below speech, but above the noise of a noisy room.
        let threshold = max(0.002, loud * 0.08, min(floor * 2, loud * 0.25))
        var best = 0..<0
        var runStart = 0
        for i in 0...frames where i == frames || rms[i] >= threshold {
            // Ties go to the later pause, so the chunk is as long as it can be.
            if i - runStart >= max(best.count, 1) { best = runStart..<i }
            runStart = i + 1
        }
        guard best.count >= 15 else { return quietestPoint(s, within: within) }  // 150 ms
        return start + (best.lowerBound + best.upperBound) * frame / 2
    }

    /// Replaces NaN and infinities with 0 and clamps to [-1, 1]. Returns how
    /// many samples needed fixing. A corrupt chunk then costs a click in the
    /// audio instead of a poisoned model input.
    @discardableResult
    public static func sanitize(_ s: UnsafeMutableBufferPointer<Float>) -> Int {
        var fixed = 0
        for i in s.indices {
            let v = s[i]
            if !v.isFinite {
                s[i] = 0
                fixed += 1
            } else if v > 1 || v < -1 {
                s[i] = max(-1, min(1, v))
                fixed += 1
            }
        }
        return fixed
    }

    public struct Analysis: Equatable {
        /// Sample range that holds speech, padded; empty when there is none.
        public var speech: Range<Int>
        public var peak: Float
        public var noiseFloor: Float
    }

    /// Finds where speech starts and ends using short-term energy against an
    /// adaptive threshold. Deliberately generous: `pad` samples are kept on
    /// both sides, and anything near the threshold counts as speech, because
    /// clipping the first syllable is worse than sending some silence.
    public static func analyze(_ s: UnsafeBufferPointer<Float>, pad: Int = rate * 3 / 10) -> Analysis {
        let frames = s.count / frame
        guard frames > 0, let base = s.baseAddress else {
            return Analysis(speech: 0..<0, peak: 0, noiseFloor: 0)
        }
        var rms = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            vDSP_rmsqv(base + f * frame, 1, &rms[f], vDSP_Length(frame))
        }
        var peak: Float = 0
        vDSP_maxmgv(base, 1, &peak, vDSP_Length(s.count))

        let sorted = rms.sorted()
        let floor = sorted[min(sorted.count - 1, sorted.count / 10)]
        let loud = sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
        // Speech has to stand clearly above the quietest tenth of the
        // recording, and above an absolute floor (about -54 dBFS) so a
        // silent room does not count as speech.
        let threshold = max(0.002, floor * 3, loud * 0.05)

        guard let first = rms.firstIndex(where: { $0 > threshold }),
              let last = rms.lastIndex(where: { $0 > threshold }) else {
            return Analysis(speech: 0..<0, peak: peak, noiseFloor: floor)
        }
        // A lone click is not speech: require 50 ms above threshold in total.
        let voiced = rms[first...last].reduce(0) { $0 + ($1 > threshold ? 1 : 0) }
        if voiced < 5 {
            return Analysis(speech: 0..<0, peak: peak, noiseFloor: floor)
        }
        let lo = max(0, first * frame - pad)
        let hi = min(s.count, (last + 1) * frame + pad)
        return Analysis(speech: lo..<hi, peak: peak, noiseFloor: floor)
    }
}
