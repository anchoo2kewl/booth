import Accelerate
import Foundation

// The "studio" part of the voice chain, for a voice recorded at home that sounds close, boomy or hollow next to a
// voice-over made in a booth:
// - tone: the take's speech is measured octave by octave and EQ'd toward the long-term balance of a finished
//   broadcast voice-over (more body in the low mids, a present 1–2 kHz, a smooth top), so any mic and room lands
//   in the same place;
// - warmth: a little gentle saturation (low harmonics, softened peaks), the density of an analogue chain;
// - room: an optional small, short, filtered ambience, so the voice sits in a space instead of in your ear.
enum Studio {
    /// Octave centres, Hz, and a broadcast voice-over's speech spectrum per octave relative to its 1 kHz octave, dB.
    static let centres: [Double] = [63, 125, 250, 500, 1000, 2000, 4000, 8000, 12000]
    static let target: [Double] = [-7, 5, 4.5, 4, 0, -3.5, -5.5, -9, -13.5]

    // MARK: Tone

    /// Speech only: the 50 ms blocks within 25 dB of the loud ones, joined.
    static func speech(_ x: [Float], fs: Double) -> [Float] {
        let blk = max(1, Int(0.05 * fs))
        let levels = DSP.blockLevels(x, fs: fs)
        guard let loud = levels.percentile(0.95) else { return x }
        var out: [Float] = []
        out.reserveCapacity(x.count)
        x.withUnsafeBufferPointer { p in
            var i = 0
            while i + blk <= p.count {
                var r: Float = 0
                vDSP_rmsqv(p.baseAddress! + i, 1, &r, vDSP_Length(blk))
                if DSP.gainToDb(r) > loud - 25 { out.append(contentsOf: p[i..<(i + blk)]) }
                i += blk
            }
        }
        return out.count > Int(fs) ? out : x
    }

    /// Level per octave band (at `centres`), dB, of `x` (speech only, as `speech` gives it).
    static func spectrum(_ x: [Float], fs: Double) -> [Double] {
        centres.map { c in
            var y = x
            for _ in 0..<2 {
                Biquad.highPass(fs: fs, f: c / 2.squareRoot(), q: 0.7071).process(&y)
                Biquad.lowPass(fs: fs, f: min(c * 2.squareRoot(), fs * 0.45), q: 0.7071).process(&y)
            }
            var r: Float = 0
            vDSP_rmsqv(y, 1, &r, vDSP_Length(y.count))
            return DSP.gainToDb(r)
        }
    }

    /// The shape relative to the mids (centred on the 125 Hz–4 kHz bands), so only balance is compared.
    static func shape(_ s: [Double]) -> [Double] {
        let mid = s[1...6].reduce(0, +) / 6
        return s.map { $0 - mid }
    }

    /// Where a take with balance `start` should land: `amount` (0…1) of the way to the broadcast balance, each
    /// octave moved at most `maxDb`.
    static func goal(_ start: [Double], amount: Double, maxDb: Double = 9) -> [Double] {
        let a = max(0, min(1, amount))
        return zip(start, shape(target)).map { s, t in s + max(-maxDb, min(maxDb, (t - s) * a)) }
    }

    /// The balance of `x`'s speech (shape of its octave spectrum).
    static func balance(_ x: [Float], fs: Double) -> [Double] { shape(spectrum(speech(x, fs: fs), fs: fs)) }

    /// EQ `x` toward the broadcast balance; `amount` 0…1 is how far. Returns the gain put on each octave, dB.
    @discardableResult
    static func matchTone(_ x: inout [Float], fs: Double, amount: Double, maxDb: Double = 9) -> [Double] {
        guard amount > 0.01, x.count > Int(fs) else { return centres.map { _ in 0 } }
        let start = balance(x, fs: fs)
        return matchTone(&x, fs: fs, goal: goal(start, amount: amount, maxDb: maxDb), start: start)
    }

    /// EQ `x` until its balance is `goal` (as `balance` measures it). Returns the gain put on each octave, dB.
    @discardableResult
    static func matchTone(_ x: inout [Float], fs: Double, goal: [Double], start: [Double]? = nil, maxDb: Double = 12) -> [Double] {
        guard x.count > Int(fs) else { return centres.map { _ in 0 } }
        var applied = centres.map { _ in 0.0 }
        // a few passes: neighbouring bands overlap, so set, measure, correct what's left
        for pass in 0..<3 {
            let now = pass == 0 ? (start ?? balance(x, fs: fs)) : balance(x, fs: fs)
            let step = zip(goal, now).map { g, n in max(-maxDb, min(maxDb, (g - n) * (pass == 0 ? 0.85 : 0.8))) }
            if step.allSatisfy({ abs($0) < 0.4 }) { break }
            for (i, c) in centres.enumerated() where abs(step[i]) >= 0.2 {
                let f: Biquad
                if i == 0 { f = Biquad.lowShelf(fs: fs, f: 90, gainDb: step[i], q: 0.7) }
                else if i == centres.count - 1 { f = Biquad.highShelf(fs: fs, f: 9000, gainDb: step[i], q: 0.7) }
                else { f = Biquad.peak(fs: fs, f: c, gainDb: step[i], q: 1.2) }
                f.process(&x)
                applied[i] += step[i]
            }
        }
        return applied
    }

    // MARK: Warmth

    /// Gentle saturation, `amount` 0…1: the loud parts lean into a soft curve and pick up some low (second and
    /// third) harmonics; quiet parts pass almost untouched. Level is kept (the loudness stage sets it anyway).
    static func warm(_ x: inout [Float], fs: Double, amount: Double) {
        guard amount > 0.01, !x.isEmpty else { return }
        let w = Float(min(1, amount))
        let pk = max(DSP.peak(x), 1e-6)
        let drive = 1 + 2.5 * w
        let norm = tanh(drive)
        for i in x.indices {
            let v = x[i] / pk
            let soft = tanh(drive * v) / norm
            // even harmonics (a touch of asymmetry, like a valve), scaled with level
            let even = 0.12 * w * v * v
            x[i] = pk * ((1 - 0.6 * w) * v + 0.6 * w * soft + even)
        }
        // the asymmetry leaves DC and a little sub; take it out
        Biquad.highPass(fs: fs, f: 30, q: 0.7071).process(&x)
    }

    // MARK: Room

    /// A small, short room (early reflections and a ~0.3 s tail, filtered to the voice's middle) mixed under the
    /// voice; `amount` 0…1 (1 is a clearly audible booth, 0.2–0.3 is felt more than heard).
    static func room(_ x: inout [Float], fs: Double, amount: Double) {
        guard amount > 0.01, !x.isEmpty else { return }
        var send = x
        Biquad.highPass(fs: fs, f: 250, q: 0.7071).process(&send)
        Biquad.lowPass(fs: fs, f: 5500, q: 0.7071).process(&send)
        let n = send.count
        var wet = [Float](repeating: 0, count: n)
        // early reflections off nearby walls
        let taps: [(ms: Double, g: Float)] = [(7.1, 0.42), (11.3, 0.34), (17.9, 0.27), (23.6, 0.22), (31.2, 0.16), (38.7, 0.12)]
        for (ms, g) in taps {
            let d = Int(ms * 0.001 * fs)
            if d < n { for i in d..<n { wet[i] += send[i - d] * g } }
        }
        // tail: four combs in parallel, then two all-passes (a small Schroeder room), RT60 about 0.3 s
        let rt = 0.3
        var tail = [Float](repeating: 0, count: n)
        for ms in [29.7, 37.1, 41.1, 43.7] {
            let d = Int(ms * 0.001 * fs)
            let fb = Float(pow(10, -3 * ms * 0.001 / rt))
            var buf = [Float](repeating: 0, count: d), k = 0
            var lp: Float = 0
            for i in 0..<n {
                let out = buf[k]
                lp = out * 0.7 + lp * 0.3        // walls soak up the highs
                buf[k] = send[i] + lp * fb
                tail[i] += out * 0.25
                k = (k + 1) % d
            }
        }
        for (ms, g) in [(5.0, Float(0.7)), (1.7, Float(0.7))] {
            let d = Int(ms * 0.001 * fs)
            var buf = [Float](repeating: 0, count: d), k = 0
            for i in 0..<n {
                let b = buf[k], v = tail[i]
                let y = -g * v + b
                buf[k] = v + g * y
                tail[i] = y
                k = (k + 1) % d
            }
        }
        for i in 0..<n { wet[i] += tail[i] }
        // level: the wet signal sits 24 dB under the dry at amount 0.25, 12 dB under at 1
        var dr: Float = 0, wr: Float = 0
        vDSP_rmsqv(x, 1, &dr, vDSP_Length(n)); vDSP_rmsqv(wet, 1, &wr, vDSP_Length(n))
        guard wr > 1e-9 else { return }
        let g = dr / wr * Float(pow(10, (-12 + 20 * log10(min(1, amount))) / 20))
        for i in 0..<n { x[i] += wet[i] * g }
    }
}
