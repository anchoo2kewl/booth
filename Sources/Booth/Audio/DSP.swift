import Accelerate
import Foundation

// MARK: - Biquad (RBJ cookbook, transposed direct form II, double-precision state)

struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0

    private static func make(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) -> Biquad {
        Biquad(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    private static func common(_ fs: Double, _ f: Double, _ q: Double) -> (cos: Double, alpha: Double) {
        let w0 = 2 * Double.pi * min(f, fs * 0.49) / fs
        return (cos(w0), sin(w0) / (2 * q))
    }

    static func highPass(fs: Double, f: Double, q: Double = 0.7071) -> Biquad {
        let (c, a) = common(fs, f, q)
        return make((1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + a, -2 * c, 1 - a)
    }

    static func lowPass(fs: Double, f: Double, q: Double = 0.7071) -> Biquad {
        let (c, a) = common(fs, f, q)
        return make((1 - c) / 2, 1 - c, (1 - c) / 2, 1 + a, -2 * c, 1 - a)
    }

    static func peak(fs: Double, f: Double, gainDb: Double, q: Double) -> Biquad {
        let A = pow(10, gainDb / 40)
        let (c, a) = common(fs, f, q)
        return make(1 + a * A, -2 * c, 1 - a * A, 1 + a / A, -2 * c, 1 - a / A)
    }

    static func lowShelf(fs: Double, f: Double, gainDb: Double, q: Double) -> Biquad {
        let A = pow(10, gainDb / 40)
        let (c, a) = common(fs, f, q)
        let s = 2 * sqrt(A) * a
        return make(A * ((A + 1) - (A - 1) * c + s), 2 * A * ((A - 1) - (A + 1) * c), A * ((A + 1) - (A - 1) * c - s),
                    (A + 1) + (A - 1) * c + s, -2 * ((A - 1) + (A + 1) * c), (A + 1) + (A - 1) * c - s)
    }

    static func highShelf(fs: Double, f: Double, gainDb: Double, q: Double) -> Biquad {
        let A = pow(10, gainDb / 40)
        let (c, a) = common(fs, f, q)
        let s = 2 * sqrt(A) * a
        return make(A * ((A + 1) + (A - 1) * c + s), -2 * A * ((A - 1) + (A + 1) * c), A * ((A + 1) + (A - 1) * c - s),
                    (A + 1) - (A - 1) * c + s, 2 * ((A - 1) - (A + 1) * c), (A + 1) - (A - 1) * c - s)
    }

    static func band(_ b: EQBand, fs: Double) -> Biquad {
        switch b.kind {
        case .peak: return peak(fs: fs, f: b.freq, gainDb: b.gainDb, q: b.q)
        case .lowShelf: return lowShelf(fs: fs, f: b.freq, gainDb: b.gainDb, q: b.q)
        case .highShelf: return highShelf(fs: fs, f: b.freq, gainDb: b.gainDb, q: b.q)
        case .lowPass: return lowPass(fs: fs, f: b.freq, q: b.q)
        }
    }

    func process(_ x: inout [Float]) {
        var z1 = 0.0, z2 = 0.0
        x.withUnsafeMutableBufferPointer { p in
            for i in 0..<p.count {
                let v = Double(p[i])
                let y = b0 * v + z1
                z1 = b1 * v - a1 * y + z2
                z2 = b2 * v - a2 * y
                p[i] = Float(y)
            }
        }
    }

    func processed(_ x: [Float]) -> [Float] { var y = x; process(&y); return y }
}

// MARK: - Real FFT wrapper (vDSP packed format: DC in re[0], Nyquist in im[0])

final class RealFFT {
    let n: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup

    init(n: Int) {
        self.n = n
        log2n = vDSP_Length(log2(Double(n)).rounded())
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Forward transform of `n` real samples into `n/2` packed complex bins (scaled by 2).
    func forward(_ input: UnsafePointer<Float>, _ re: UnsafeMutablePointer<Float>, _ im: UnsafeMutablePointer<Float>) {
        var split = DSPSplitComplex(realp: re, imagp: im)
        input.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
    }

    /// Inverse transform (result scaled by n relative to the forward input... times 2).
    func inverse(_ re: UnsafeMutablePointer<Float>, _ im: UnsafeMutablePointer<Float>, _ out: UnsafeMutablePointer<Float>) {
        var split = DSPSplitComplex(realp: re, imagp: im)
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
        out.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(n / 2)) }
    }
}

// MARK: - Processing stages

enum DSP {
    static func dbToGain(_ db: Double) -> Float { Float(pow(10, db / 20)) }
    static func gainToDb(_ g: Float) -> Double { 20 * log10(max(Double(g), 1e-12)) }

    static func applyGain(_ x: inout [Float], db: Double) {
        guard db != 0 else { return }
        var g = dbToGain(db)
        vDSP_vsmul(x, 1, &g, &x, 1, vDSP_Length(x.count))
    }

    /// Sorted RMS levels (dBFS) of `blockMs` blocks, skipping digital silence (padding before a pass starts, etc.).
    static func blockLevels(_ x: [Float], fs: Double, blockMs: Double = 50) -> [Double] {
        let blk = max(1, Int(blockMs * 0.001 * fs))
        var out: [Double] = []
        x.withUnsafeBufferPointer { p in
            var i = 0
            while i + blk <= p.count {
                var r: Float = 0
                vDSP_rmsqv(p.baseAddress! + i, 1, &r, vDSP_Length(blk))
                if r > 1e-7 { out.append(gainToDb(r)) }
                i += blk
            }
        }
        return out.sorted()
    }

    static func peak(_ x: [Float]) -> Float {
        var m: Float = 0
        vDSP_maxmgv(x, 1, &m, vDSP_Length(x.count))
        return m
    }

    /// 4th-order Butterworth high-pass (24 dB/oct).
    static func highPass(_ x: inout [Float], fs: Double, hz: Double) {
        Biquad.highPass(fs: fs, f: hz, q: 0.5412).process(&x)
        Biquad.highPass(fs: fs, f: hz, q: 1.3066).process(&x)
    }

    static func eq(_ x: inout [Float], fs: Double, bands: [EQBand]) {
        for b in bands where b.enabled {
            if b.kind != .lowPass, abs(b.gainDb) < 0.01 { continue }
            Biquad.band(b, fs: fs).process(&x)
        }
    }

    /// Single-pole envelope coefficient for a time constant.
    static func coef(_ ms: Double, _ fs: Double) -> Float { Float(exp(-1 / (max(ms, 0.01) * 0.001 * fs))) }

    // MARK: Spectral denoise

    /// STFT Wiener-style noise suppression. The noise profile is learned from the quietest 10% of frames,
    /// so it works on any take that has a few pauses.
    static func denoise(_ x: [Float], fs: Double, reductionDb: Double, strength: Double,
                        progress: ((Double) -> Void)? = nil) -> [Float] {
        let n = fs > 64000 ? 4096 : 2048
        let hop = n / 4
        let bins = n / 2 + 1
        guard x.count > n * 4 else { return x }

        // Pad so every input sample is covered by 4 frames.
        var padded = [Float](repeating: 0, count: n)
        padded.append(contentsOf: x)
        padded.append(contentsOf: [Float](repeating: 0, count: n + hop))
        let frames = (padded.count - n) / hop + 1

        var window = [Float](repeating: 0, count: n)
        for i in 0..<n { window[i] = sqrtf(0.5 - 0.5 * cosf(2 * .pi * Float(i) / Float(n))) }

        let fft = RealFFT(n: n)
        var frame = [Float](repeating: 0, count: n)
        var re = [Float](repeating: 0, count: n / 2)
        var im = [Float](repeating: 0, count: n / 2)
        var power = [Float](repeating: 0, count: bins)

        func spectrum(_ f: Int) {
            padded.withUnsafeBufferPointer { p in
                vDSP_vmul(p.baseAddress! + f * hop, 1, window, 1, &frame, 1, vDSP_Length(n))
            }
            fft.forward(frame, &re, &im)
            power[0] = re[0] * re[0]
            power[n / 2] = im[0] * im[0]
            for k in 1..<(n / 2) { power[k] = re[k] * re[k] + im[k] * im[k] }
        }

        // 1. Noise profile from quiet frames fully inside the real signal.
        var energies: [(Int, Float)] = []
        let firstReal = n / hop, lastReal = (n + x.count - n) / hop
        if lastReal > firstReal {
            padded.withUnsafeBufferPointer { p in
                for f in firstReal..<lastReal {
                    var e: Float = 0
                    vDSP_svesq(p.baseAddress! + f * hop, 1, &e, vDSP_Length(n))
                    if e > 1e-10 { energies.append((f, e)) }
                }
            }
        }
        guard energies.count >= 16 else { return x }
        energies.sort { $0.1 < $1.1 }
        let pick = max(8, energies.count / 10)
        var noise = [Float](repeating: 0, count: bins)
        for (f, _) in energies.prefix(pick) {
            spectrum(f)
            vDSP_vadd(noise, 1, power, 1, &noise, 1, vDSP_Length(bins))
        }
        var inv = 1 / Float(pick)
        vDSP_vsmul(noise, 1, &inv, &noise, 1, vDSP_Length(bins))

        // 2. Filter.
        let floorGain = dbToGain(-abs(reductionDb))
        let alpha = Float(max(0.5, strength))
        var gain = [Float](repeating: 1, count: bins)
        var smooth = [Float](repeating: 1, count: bins)
        var raw = [Float](repeating: 1, count: bins)
        var out = [Float](repeating: 0, count: padded.count)
        var ola = [Float](repeating: 0, count: n)
        // sqrt-Hann in and out = Hann, which sums to 2 at 75% overlap; zrip forward ×2 and inverse ×n add 2n.
        let scale = 1 / Float(4 * n)
        let attack: Float = 0.2, release: Float = 0.65

        for f in 0..<frames {
            spectrum(f)
            for k in 0..<bins {
                let p = max(power[k], 1e-20)
                raw[k] = max(floorGain, 1 - alpha * noise[k] / p)
            }
            // Frequency smoothing (3-tap) tames isolated "musical noise" bins.
            gain[0] = raw[0]
            gain[bins - 1] = raw[bins - 1]
            for k in 1..<(bins - 1) { gain[k] = 0.25 * raw[k - 1] + 0.5 * raw[k] + 0.25 * raw[k + 1] }
            // Time smoothing: opens fast, closes slowly.
            for k in 0..<bins {
                let c = gain[k] > smooth[k] ? attack : release
                smooth[k] = c * smooth[k] + (1 - c) * gain[k]
            }
            re[0] *= smooth[0]
            im[0] *= smooth[n / 2]
            for k in 1..<(n / 2) { re[k] *= smooth[k]; im[k] *= smooth[k] }
            fft.inverse(&re, &im, &ola)
            vDSP_vmul(ola, 1, window, 1, &ola, 1, vDSP_Length(n))
            out.withUnsafeMutableBufferPointer { o in
                let base = o.baseAddress! + f * hop
                vDSP_vadd(base, 1, ola, 1, base, 1, vDSP_Length(n))
            }
            if f % 512 == 0 { progress?(Double(f) / Double(frames)) }
        }
        var s = scale
        var result = Array(out[n..<(n + x.count)])
        vDSP_vsmul(result, 1, &s, &result, 1, vDSP_Length(result.count))
        return result
    }

    // MARK: Tone remover (whine, hum, beeps from chargers, monitors, interfaces)

    struct Tone: Codable, Equatable { var freq: Double; var excessDb: Double }

    /// Steady narrow peaks in the quiet parts of the take: bins that stand out from the spectrum around them in
    /// most of the quietest frames. Voice harmonics move with pitch and never stay on one bin, so they don't count.
    static func findTones(_ x: [Float], fs: Double, minExcessDb: Double = 6, maxTones: Int = 8) -> [Tone] {
        let n = 8192, hop = n / 2, half = n / 2
        guard x.count > n * 4 else { return [] }
        var energies: [(Int, Float)] = []
        x.withUnsafeBufferPointer { p in
            var i = 0
            while i + n <= p.count {
                var e: Float = 0
                vDSP_svesq(p.baseAddress! + i, 1, &e, vDSP_Length(n))
                if e > 1e-10 { energies.append((i, e)) }
                i += hop
            }
        }
        guard energies.count >= 8 else { return [] }
        energies.sort { $0.1 < $1.1 }
        let quiet = energies.prefix(energies.count * 2 / 5)
        let fft = RealFFT(n: n)
        var win = [Float](repeating: 0, count: n)
        vDSP_hann_window(&win, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var frame = [Float](repeating: 0, count: n)
        var re = [Float](repeating: 0, count: half), im = re
        var db = [Double](repeating: 0, count: half), prefix = [Double](repeating: 0, count: half + 1)
        var hits = [Int](repeating: 0, count: half), excessSum = [Double](repeating: 0, count: half)
        let binHz = fs / Double(n)
        let ctx = max(6, Int(150 / binHz))
        let lo = max(3, Int(45 / binHz)), hi = min(half - ctx - 1, Int(min(15000, fs / 2 - 500) / binHz))
        x.withUnsafeBufferPointer { p in
            for (i, _) in quiet {
                vDSP_vmul(p.baseAddress! + i, 1, win, 1, &frame, 1, vDSP_Length(n))
                fft.forward(frame, &re, &im)
                for k in 1..<half {
                    db[k] = 10 * log10(max(Double(re[k] * re[k] + im[k] * im[k]), 1e-30))
                    prefix[k + 1] = prefix[k] + db[k]
                }
                for k in lo...hi where db[k] >= db[k - 1] && db[k] > db[k + 1] {
                    // Mean of the neighbourhood, leaving out the peak's own skirt (±2 bins).
                    let l = max(1, k - ctx), r = k + ctx
                    let around = (prefix[r + 1] - prefix[l]) - (prefix[k + 3] - prefix[k - 2])
                    let excess = db[k] - around / Double(r - l + 1 - 5)
                    if excess >= minExcessDb {
                        // Tolerate a bin of drift either side.
                        for j in (k - 1)...(k + 1) { hits[j] += 1; excessSum[j] += excess }
                    }
                }
            }
        }
        let frames = Double(quiet.count)
        var out: [Tone] = []
        for k in (lo...hi).sorted(by: { hits[$0] > hits[$1] }) {
            guard out.count < maxTones, Double(hits[k]) / frames >= 0.4 else { break }
            let f = Double(k) * binHz
            if out.contains(where: { abs($0.freq - f) < max(20, f * 0.01) }) { continue }
            out.append(Tone(freq: f, excessDb: excessSum[k] / Double(hits[k])))
        }
        return out
    }

    /// Narrow notches at each tone, as deep as the tone stands out (bandwidth ~0.7% of frequency, so it can drift).
    static func removeTones(_ x: inout [Float], fs: Double, tones: [Tone]) {
        for t in tones {
            let bw = min(60, max(4, t.freq * 0.007))
            Biquad.peak(fs: fs, f: t.freq, gainDb: -min(30, t.excessDb + 3), q: t.freq / bw).process(&x)
        }
    }

    // MARK: Gate (downward expander with range)

    static func gate(_ x: inout [Float], fs: Double, thresholdDb: Double, rangeDb: Double, releaseMs: Double) {
        let atk = coef(1, fs), rel = coef(releaseMs, fs), envRel = coef(30, fs)
        let thr = dbToGain(thresholdDb)
        let floorG = dbToGain(-abs(rangeDb))
        let hold = Int(0.05 * fs)
        var env: Float = 0, g: Float = 1, held = 0
        for i in 0..<x.count {
            let a = abs(x[i])
            env = a > env ? a : envRel * env + (1 - envRel) * a
            let target: Float
            if env >= thr { target = 1; held = hold } else if held > 0 { target = 1; held -= 1 } else { target = floorG }
            g = target > g ? atk * g + (1 - atk) * target : rel * g + (1 - rel) * target
            x[i] *= g
        }
    }

    // MARK: De-esser (split-band: only the band above `freq` is turned down)

    static func deess(_ x: inout [Float], fs: Double, freq: Double, thresholdDb: Double, maxDb: Double) {
        let low = Biquad.lowPass(fs: fs, f: freq, q: 0.7071).processed(x)
        let atk = coef(0.5, fs), rel = coef(60, fs)
        let thr = Float(thresholdDb), maxRed = Float(maxDb)
        var env: Float = 0
        for i in 0..<x.count {
            let hi = x[i] - low[i]
            let a = abs(hi)
            env = a > env ? atk * env + (1 - atk) * a : rel * env + (1 - rel) * a
            let lvl = 20 * log10f(max(env, 1e-9))
            guard lvl > thr else { continue }
            let red = min(maxRed, (lvl - thr) * 0.75)
            let g = powf(10, -red / 20)
            x[i] = low[i] + hi * g
        }
    }

    // MARK: Compressor (feed-forward, soft knee, log-domain smoothing)

    static func compress(_ x: inout [Float], fs: Double, thresholdDb: Double, ratio: Double, attackMs: Double,
                         releaseMs: Double, kneeDb: Double, makeupDb: Double) {
        let atk = coef(attackMs, fs), rel = coef(releaseMs, fs)
        let t = Float(thresholdDb), r = Float(max(1, ratio)), w = Float(max(0, kneeDb))
        let makeup = Float(makeupDb)
        var gr: Float = 0 // gain reduction in dB (>= 0)
        for i in 0..<x.count {
            let lvl = 20 * log10f(max(abs(x[i]), 1e-9))
            let over = lvl - t
            var target: Float
            if 2 * over < -w { target = 0 }
            else if w > 0, 2 * abs(over) <= w {
                let d = over + w / 2
                target = (1 - 1 / r) * d * d / (2 * w)
            } else { target = over * (1 - 1 / r) }
            gr = target > gr ? atk * gr + (1 - atk) * target : rel * gr + (1 - rel) * target
            x[i] *= powf(10, (makeup - gr) / 20)
        }
    }

    // MARK: Lookahead limiter (sample-peak safe)

    /// Inter-sample peak estimate (dBFS): Catmull-Rom interpolation at 3 points between each pair of samples (4x).
    static func truePeakDb(_ x: [Float]) -> Double {
        guard x.count > 3 else { return gainToDb(peak(x)) }
        var m = Double(peak(x))
        for i in 1..<(x.count - 2) {
            let p0 = Double(x[i - 1]), p1 = Double(x[i]), p2 = Double(x[i + 1]), p3 = Double(x[i + 2])
            // Only bother where the neighbours are already near the peak.
            if max(abs(p1), abs(p2)) < m * 0.7 { continue }
            for t in [0.25, 0.5, 0.75] {
                let v = 0.5 * ((2 * p1) + (-p0 + p2) * t + (2 * p0 - 5 * p1 + 4 * p2 - p3) * t * t
                               + (-p0 + 3 * p1 - 3 * p2 + p3) * t * t * t)
                m = max(m, abs(v))
            }
        }
        return 20 * log10(max(m, 1e-12))
    }

    static func limit(_ x: inout [Float], fs: Double, ceilingDb: Double, lookaheadMs: Double, releaseMs: Double) {
        let count = x.count
        guard count > 0 else { return }
        let L = max(1, Int(lookaheadMs * 0.001 * fs))
        let ceilG = dbToGain(ceilingDb)
        var absx = [Float](repeating: 0, count: count + L)
        vDSP_vabs(x, 1, &absx, 1, vDSP_Length(count))
        // env[i] = max |x| over [i, i+L)
        var env = [Float](repeating: 0, count: count)
        vDSP_vswmax(absx, 1, &env, 1, vDSP_Length(count), vDSP_Length(L))
        // Required gain, instant attack, exponential release toward 1.
        let rc = coef(releaseMs, fs)
        var g = [Float](repeating: 1, count: count)
        var prev: Float = 1
        for i in 0..<count {
            let need = env[i] > ceilG ? ceilG / env[i] : 1
            let released = 1 - (1 - prev) * rc
            prev = min(need, released)
            g[i] = prev
        }
        // Trailing box average over L samples: each contributing gain already covers sample i, so peaks stay under the ceiling.
        var acc: Double = 0
        var hist = [Float](repeating: 1, count: L)
        acc = Double(L)
        for i in 0..<count {
            acc += Double(g[i]) - Double(hist[i % L])
            hist[i % L] = g[i]
            let avg = Float(acc / Double(L))
            x[i] = max(-ceilG, min(ceilG, x[i] * avg))
        }
    }
}

extension Array where Element == Double {
    /// `q` in 0…1 of an already sorted array.
    func percentile(_ q: Double) -> Double? {
        isEmpty ? nil : self[Swift.min(count - 1, Swift.max(0, Int(Double(count - 1) * q)))]
    }
}
