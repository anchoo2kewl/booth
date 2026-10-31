import Foundation

// Plosive reduction: a "p" or "b" right into the mic is a burst of very low thump (mostly under ~150 Hz) that
// outweighs the speech band for a few tens of milliseconds. The signal is split into that low band and the rest
// (they add back exactly), the low band's level is compared with the speech band's, and only while the thump
// clearly dominates is the low band pulled down. Voiced speech, whose fundamental sits in the same low band but
// never outweighs its own speech band like that, is left alone.
enum Plosives {
    /// - Parameters:
    ///   - hz: top of the low band that's turned down
    ///   - reductionDb: the most it's turned down
    ///   - sensitivity: 0…1; higher catches milder pops (the thump band has to be 11 dB past its usual balance with
    ///     speech at 0, 4 dB at 1)
    /// - Returns: how many pops were reduced
    @discardableResult
    static func reduce(_ x: inout [Float], fs: Double, hz: Double = 180, reductionDb: Double = 14, sensitivity: Double = 0.75) -> Int {
        let n = x.count
        guard n > 0, reductionDb > 0.1 else { return 0 }
        // complementary split, low + (x − low) == x, with the low band filtered forward and back (zero phase) so the
        // rest really has no low band left in it (a one-way filter shifts the low band's phase, and x − low keeps it)
        var low = x
        Biquad.lowPass(fs: fs, f: hz).process(&low)
        low.reverse()
        Biquad.lowPass(fs: fs, f: hz).process(&low)
        low.reverse()
        // what's measured: the thump band (40–150 Hz) against the speech band (300–3000 Hz)
        var blast = x
        Biquad.highPass(fs: fs, f: 40).process(&blast)
        Biquad.lowPass(fs: fs, f: 150).process(&blast)
        Biquad.lowPass(fs: fs, f: 150).process(&blast)
        var mid = x
        Biquad.highPass(fs: fs, f: 300).process(&mid)
        Biquad.lowPass(fs: fs, f: 3000).process(&mid)
        // envelopes in dB: fast attack (1 ms), 20 ms release
        func env(_ s: [Float]) -> [Float] {
            let a = Float(exp(-1 / (0.001 * fs))), r = Float(exp(-1 / (0.020 * fs)))
            var e: Float = 0
            return s.map { v in let p = v * v; e = p > e ? a * e + (1 - a) * p : r * e + (1 - r) * p; return 10 * log10(e + 1e-12) }
        }
        let le = env(blast), me = env(mid)
        // ignore near-silence: the low band has to be within 30 dB of the take's loud speech
        let loud = me.sorted()[min(n - 1, Int(Double(n) * 0.95))]
        // judged against this take's own balance: how far the thump band usually sits from speech while talking
        // (a close mic and a deep voice put more there), and a pop is well past that
        let usual: Float = {
            var d: [Float] = []
            for i in stride(from: 0, to: n, by: 480) where me[i] > loud - 25 { d.append(le[i] - me[i]) }
            return d.isEmpty ? 0 : d.sorted()[d.count / 2]
        }()
        let threshold = usual + Float(11 - 7 * max(0, min(1, sensitivity)))
        // target gain on the low band, smoothed: 2 ms attack, 60 ms release
        let ga = Float(exp(-1 / (0.002 * fs))), gr = Float(exp(-1 / (0.060 * fs)))
        var gain = [Float](repeating: 0, count: n)
        var g: Float = 0, pops = 0, inPop = false, lastPop = -Int(fs)
        for i in 0..<n {
            let excess = le[i] - me[i] - threshold
            let target: Float = (excess > 0 && le[i] > loud - 32) ? -min(Float(reductionDb), excess * 2 + 3) : 0
            g = target < g ? ga * g + (1 - ga) * target : gr * g + (1 - gr) * target
            if target < -3 { if !inPop, i - lastPop > Int(0.12 * fs) { pops += 1 }; inPop = true; lastPop = i } else if target == 0 { inPop = false }
            gain[i] = g
        }
        // Files are processed whole, so look ahead: each sample takes the deepest cut due in the next 15 ms, which
        // catches the pop's onset (its loudest part, gone before a detector that only looks back could react).
        let L = Int(0.015 * fs)
        var dq = [Int](), head = 0
        for i in stride(from: n - 1, through: 0, by: -1) {
            while dq.count > head, gain[dq[dq.count - 1]] >= gain[i] { dq.removeLast() }
            dq.append(i)
            while dq[head] > i + L { head += 1 }
            x[i] = (x[i] - low[i]) + low[i] * pow(10, gain[dq[head]] / 20)
        }
        return pops
    }
}
