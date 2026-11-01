import Accelerate
import Foundation

// Silence between words: breaths, gulps, lip smacks and room noise in the pauses are turned down (to nothing at
// 100%). Speech is found by what breaths and gulps don't have: a pitch. Voiced stretches are kept, then each is
// widened onto the consonants at its edges ("s", "t", "f", a "p" burst: unvoiced but bright and close to the word),
// and everything else is a gap: the breath before a phrase, a voiced sigh or hum after it, a gulp. The mask is measured early (on the cleaned voice, before any room is added) and
// applied last, with short fades so word edges stay natural.
enum Gaps {
    /// Per 10 ms frame: is it speech (keep) or a gap?
    static func speechMask(_ x: [Float], fs: Double) -> [Bool] {
        let hop = max(1, Int(0.01 * fs))
        let n = x.count / hop
        guard n > 10 else { return [Bool](repeating: true, count: n) }
        // levels per frame, and the take's loud speech
        let lv: [Double] = (0..<n).map { i in
            var r: Float = 0
            x.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + i * hop, 1, &r, vDSP_Length(hop)) }
            return DSP.gainToDb(r)
        }
        let loud = lv.sorted().percentile(0.95) ?? -20
        // bright share: energy above 2.5 kHz against all of it (fricatives are bright, breaths and gulps less so)
        var hi = x
        Biquad.highPass(fs: fs, f: 2500, q: 0.7071).process(&hi)
        Biquad.highPass(fs: fs, f: 2500, q: 0.7071).process(&hi)
        let bright: [Double] = (0..<n).map { i in
            var a: Float = 0, b: Float = 0
            x.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + i * hop, 1, &a, vDSP_Length(hop)) }
            hi.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + i * hop, 1, &b, vDSP_Length(hop)) }
            return a > 1e-12 ? Double(b / a) : 0
        }
        let voiced = voicing(x, fs: fs, frames: n, loud: loud, levels: lv)
        var keep = voiced
        // widen each voiced run onto the word around it. After it: up to 250 ms through frames that are loud (within
        // 20 dB of speech) or bright and within 32 dB (a consonant: "s", "t"), always 60 ms (the vowel's decay). Before
        // it: only through what's plainly part of the word (within 28 dB, or a bright fricative within 32 dB), crossing a gap
        // only to reach a consonant burst, so the breath taken just before a phrase stays out.
        func wordy(_ j: Int) -> Bool { lv[j] > loud - 20 || (bright[j] > 0.45 && lv[j] > loud - 32) }
        func onset(_ j: Int) -> Bool { lv[j] > loud - 28 || (bright[j] > 0.6 && lv[j] > loud - 32) }
        // a stop consonant ("t", "k", "ch", "p") at a word's end has a short closure (near silence) before its burst,
        // so after a word the search crosses a dip of up to 80 ms when the word carries on after it
        func after(from i: Int) -> Int {
            var j = i + 1, last = i, dip = 0
            while j < n, j - i <= 25 {
                if wordy(j) { last = j; dip = 0 } else { dip += 1; if dip > 8 { break } }
                j += 1
            }
            return last
        }
        for i in 0..<n where voiced[i] && (i == 0 || !voiced[i - 1]) {
            var a = i
            while a > 0, i - a < 15, onset(a - 1) { a -= 1 }
            // a consonant burst ("t", "k", "p") just before, across its closure: sharp and within 18 dB of speech,
            // which a breath never is
            if let burst = stride(from: a - 1, through: max(0, a - 12), by: -1).first(where: { lv[$0] > loud - 18 }) {
                a = burst
                while a > 0, a - burst < 3, onset(a - 1) { a -= 1 }
            }
            for k in max(0, min(a, i - 1))..<i { keep[k] = true }
        }
        for i in 0..<n where voiced[i] && (i == n - 1 || !voiced[i + 1]) {
            let b = max(after(from: i), min(n - 1, i + 6))
            for k in (i + 1)...max(i + 1, b) where k < n { keep[k] = true }
        }
        // a gap shorter than 60 ms is inside a word or between two run together: leave it
        var i = 0
        while i < n {
            if keep[i] { i += 1; continue }
            var j = i
            while j < n && !keep[j] { j += 1 }
            if j - i < 6 && i > 0 && j < n { for k in i..<j { keep[k] = true } }
            i = j
        }
        // a stretch with no voiced sound near speaking level (30 ms of it within 20 dB) is a voiced breath, a hum or a
        // gulp, unless it sits within 220 ms of real speech (the far end of a word: "ch", a soft "and")
        var runs: [(a: Int, b: Int, word: Bool)] = []
        i = 0
        while i < n {
            if !keep[i] { i += 1; continue }
            var j = i
            while j < n && keep[j] { j += 1 }
            runs.append((i, j, (i..<j).filter { voiced[$0] && lv[$0] > loud - 20 }.count >= 3))
            i = j
        }
        for (r, run) in runs.enumerated() where !run.word {
            let near = runs.indices.contains { o in o != r && runs[o].word && (runs[o].b <= run.a ? run.a - runs[o].b : runs[o].a - run.b) <= 22 }
            if !near || run.b - run.a < 5 { for k in run.a..<run.b { keep[k] = false } }
        }
        // trim each stretch's ends back to where it's within 35 dB of speech (room tone and breath noise at its edges)
        i = 0
        while i < n {
            if !keep[i] { i += 1; continue }
            var j = i
            while j < n && keep[j] { j += 1 }
            var a = i, b = j - 1
            while a < b, lv[a] < loud - 35 { keep[a] = false; a += 1 }
            while b > a, lv[b] < loud - 35 { keep[b] = false; b -= 1 }
            i = j
        }
        return keep
    }

    /// Voiced frames: a clear pitch (60–400 Hz) by normalised autocorrelation on a 30 ms window, at speaking level.
    static func voicing(_ x: [Float], fs: Double, frames n: Int, loud: Double, levels lv: [Double]) -> [Bool] {
        let ac = voicingScores(x, fs: fs, frames: n, loud: loud, levels: lv)
        return (0..<n).map { ac[$0] > 0.5 && lv[$0] > loud - 30 }
    }

    /// Per frame, the strongest normalised autocorrelation at a pitch lag (0 when quiet).
    static func voicingScores(_ x: [Float], fs: Double, frames n: Int, loud: Double, levels lv: [Double]) -> [Float] {
        // work at 8 kHz on the band where pitch shows (60–1000 Hz)
        var y = x
        Biquad.highPass(fs: fs, f: 60, q: 0.7071).process(&y)
        Biquad.lowPass(fs: fs, f: 1000, q: 0.7071).process(&y)
        Biquad.lowPass(fs: fs, f: 1000, q: 0.7071).process(&y)
        let dec = max(1, Int((fs / 8000).rounded()))
        let r = fs / Double(dec)
        let d = stride(from: 0, to: y.count, by: dec).map { y[$0] }
        let hop = Double(d.count) / Double(n)
        let win = Int(0.03 * r), lo = Int(r / 400), hiLag = Int(r / 60)
        var out = [Float](repeating: 0, count: n)
        d.withUnsafeBufferPointer { p in
            guard let b = p.baseAddress else { return }
            for i in 0..<n where lv[i] > loud - 40 {
                let c = Int(Double(i) * hop + hop / 2)
                let a = c - win / 2
                guard a >= 0, a + win + hiLag < d.count else { continue }
                var e0: Float = 0
                vDSP_svesq(b + a, 1, &e0, vDSP_Length(win))
                guard e0 > 1e-10 else { continue }
                var best: Float = 0
                for lag in lo...hiLag {
                    var xy: Float = 0, e1: Float = 0
                    vDSP_dotpr(b + a, 1, b + a + lag, 1, &xy, vDSP_Length(win))
                    vDSP_svesq(b + a + lag, 1, &e1, vDSP_Length(win))
                    let v = xy / max(1e-12, (e0 * e1).squareRoot())
                    if v > best { best = v }
                }
                out[i] = best
            }
        }
        return out
    }

    struct Frame { var level: Double; var bright: Double; var ac: Float; var voiced: Bool; var keep: Bool }

    /// What the detector sees per frame (for gap-test dump).
    static func debug(_ x: [Float], fs: Double) -> [Frame] {
        let hop = max(1, Int(0.01 * fs)), n = x.count / hop
        let lv: [Double] = (0..<n).map { i in var r: Float = 0; x.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + i * hop, 1, &r, vDSP_Length(hop)) }; return DSP.gainToDb(r) }
        let loud = lv.sorted().percentile(0.95) ?? -20
        var hi = x
        Biquad.highPass(fs: fs, f: 2500, q: 0.7071).process(&hi)
        Biquad.highPass(fs: fs, f: 2500, q: 0.7071).process(&hi)
        let ac = voicingScores(x, fs: fs, frames: n, loud: loud, levels: lv)
        let keep = speechMask(x, fs: fs)
        return (0..<n).map { i in
            var a: Float = 0, b: Float = 0
            x.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + i * hop, 1, &a, vDSP_Length(hop)) }
            hi.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + i * hop, 1, &b, vDSP_Length(hop)) }
            return Frame(level: lv[i] - loud, bright: a > 1e-12 ? Double(b / a) : 0, ac: ac[i], voiced: ac[i] > 0.5 && lv[i] > loud - 30, keep: i < keep.count && keep[i])
        }
    }

    /// Turn the gaps down: `amount` 1 is silence, 0.5 is −30 dB, 0 leaves them. Fades of 15 ms into a word and
    /// 60 ms out of one (so a word's natural decay and the room's tail aren't chopped).
    static func apply(_ x: inout [Float], fs: Double, mask: [Bool], amount: Double) {
        guard amount > 0.01, !mask.isEmpty else { return }
        let hop = max(1, Int(0.01 * fs))
        let floorG: Float = amount >= 0.995 ? 0 : Float(pow(10, -60 * amount / 20))
        // per frame target, then smoothed: fast to open (before the word, so it's open by its start), slow to close
        var target = mask.map { $0 ? Float(1) : floorG }
        // open 10 ms early (look ahead), so the attack is done by the word's first sound
        for i in 0..<target.count where mask[i] && i > 0 { target[i - 1] = 1 }
        let n = x.count
        let up = Float(exp(-1 / (0.005 * fs))), down = Float(exp(-1 / (0.025 * fs)))
        var g: Float = 1
        for i in 0..<n {
            let t = target[min(target.count - 1, i / hop)]
            g = t > g ? up * g + (1 - up) * t : down * g + (1 - down) * t
            x[i] *= g < 1e-4 && floorG == 0 ? 0 : g
        }
    }
}
