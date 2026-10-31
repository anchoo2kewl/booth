import Accelerate
import Foundation

/// Objective checks on a music bed, standing in for listening: loudness and peaks, DC and clipping, spectral
/// balance and harsh resonances, clicks in the envelope, and a clean tail.
struct MusicAnalysis: Codable {
    var duration: Double
    var lufs: Double
    var truePeak: Double
    var samplePeak: Double
    var dcOffset: Double
    var clipped: Int
    /// Level per octave band (63 Hz … 16 kHz centres), relative to the loudest band, dB.
    var octaves: [Double]
    /// Worst narrow peak above the local spectral trend between 1 and 8 kHz, dB (harsh resonance if > ~10).
    var harshness: Double
    var harshnessHz: Double
    /// Biggest rise between consecutive 5 ms blocks while the music is playing, dB (clicks if > ~15).
    var maxJump: Double
    /// RMS of the last 0.25 s, dBFS.
    var tailDb: Double
    /// Level 2 s before the end minus the level 0.5 s before it, dB (positive = fading out).
    var tailDecay: Double
    /// L/R correlation (1 = mono).
    var correlation: Double

    var problems: [String] {
        var p: [String] = []
        if clipped > 0 { p.append("\(clipped) clipped samples") }
        if truePeak > -0.9 { p.append(String(format: "true peak %.1f dBTP", truePeak)) }
        if abs(dcOffset) > 1e-3 { p.append(String(format: "DC offset %.4f", dcOffset)) }
        if harshness > 10 { p.append(String(format: "harsh resonance +%.1f dB at %.0f Hz", harshness, harshnessHz)) }
        if maxJump > 18 { p.append(String(format: "click-like jump of %.1f dB", maxJump)) }
        if tailDb > -45 { p.append(String(format: "ends abruptly (last 0.25 s at %.0f dBFS)", tailDb)) }
        return p
    }

    static let bandCentres: [Double] = [63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    static func of(_ b: StereoBuffer) -> MusicAnalysis {
        let fs = b.sampleRate
        let mono = b.mono
        var meanL: Float = 0, meanR: Float = 0
        vDSP_meanv(b.left, 1, &meanL, vDSP_Length(b.count))
        vDSP_meanv(b.right, 1, &meanR, vDSP_Length(b.count))
        let clipped = b.left.filter { abs($0) >= 0.999 }.count + b.right.filter { abs($0) >= 0.999 }.count

        // Average power spectrum (Hann, 8192, half overlap).
        let N = 8192
        let fft = RealFFT(n: N)
        var window = [Float](repeating: 0, count: N)
        vDSP_hann_window(&window, vDSP_Length(N), Int32(vDSP_HANN_NORM))
        var power = [Double](repeating: 0, count: N / 2)
        var frames = 0
        var re = [Float](repeating: 0, count: N / 2), im = re
        var frame = [Float](repeating: 0, count: N)
        var start = 0
        while start + N <= mono.count {
            vDSP_vmul(Array(mono[start..<(start + N)]), 1, window, 1, &frame, 1, vDSP_Length(N))
            frame.withUnsafeBufferPointer { p in
                re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
                    fft.forward(p.baseAddress!, r.baseAddress!, i.baseAddress!)
                } }
            }
            for k in 1..<(N / 2) { power[k] += Double(re[k] * re[k] + im[k] * im[k]) }
            frames += 1
            start += N / 2
        }
        let binHz = fs / Double(N)
        var octaves: [Double] = []
        for c in bandCentres {
            let lo = Int(c / sqrt(2) / binHz), hi = min(N / 2 - 1, Int(c * sqrt(2) / binHz))
            var e = 0.0
            if hi > lo { for k in max(1, lo)...hi { e += power[k] } }
            octaves.append(10 * log10(max(e, 1e-20)))
        }
        let top = octaves.max() ?? 0
        octaves = octaves.map { $0 - top }

        // Harshness: 1/24-octave smoothed spectrum against a 1/3-octave trend, 1–8 kHz.
        func smooth(_ frac: Double, at k: Int) -> Double {
            let f = Double(k) * binHz
            let lo = max(1, Int(f / pow(2, frac / 2) / binHz)), hi = min(N / 2 - 1, Int(f * pow(2, frac / 2) / binHz))
            var e = 0.0
            for j in lo...max(lo, hi) { e += power[j] }
            return 10 * log10(max(e / Double(max(1, hi - lo + 1)), 1e-20))
        }
        var harsh = -Double.infinity, harshHz = 0.0
        if frames > 0 {
            var k = Int(1000 / binHz)
            while Double(k) * binHz < 8000 {
                let d = smooth(1.0 / 24, at: k) - smooth(1.0 / 3, at: k)
                if d > harsh { harsh = d; harshHz = Double(k) * binHz }
                k += 2
            }
        }

        // Envelope: 5 ms RMS. A click is a block far above the loudest of the 20 ms before it.
        let hop = max(1, Int(0.005 * fs))
        var levels: [Double] = []
        var i = 0
        while i + hop <= mono.count {
            var ms: Float = 0
            mono.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + i, 1, &ms, vDSP_Length(hop)) }
            levels.append(10 * log10(max(Double(ms), 1e-20)))
            i += hop
        }
        var jump = 0.0
        for j in 4..<max(4, levels.count) where levels[j] > -50 {
            jump = max(jump, levels[j] - max(levels[j - 1], levels[j - 2], levels[j - 3], levels[j - 4], -60))
        }
        func rmsDb(_ from: Double, _ len: Double) -> Double {
            let a = max(0, Int(from * fs)), e = min(mono.count, a + Int(len * fs))
            guard e > a else { return -120 }
            var ms: Float = 0
            mono.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + a, 1, &ms, vDSP_Length(e - a)) }
            return 10 * log10(max(Double(ms), 1e-20))
        }
        let d = b.duration
        var dot: Float = 0, ll: Float = 0, rr: Float = 0
        vDSP_dotpr(b.left, 1, b.right, 1, &dot, vDSP_Length(b.count))
        vDSP_svesq(b.left, 1, &ll, vDSP_Length(b.count))
        vDSP_svesq(b.right, 1, &rr, vDSP_Length(b.count))
        return MusicAnalysis(
            duration: d, lufs: MusicLevels.integrated(b.left, b.right, fs: fs), truePeak: MusicLevels.truePeak(b),
            samplePeak: DSP.gainToDb(max(DSP.peak(b.left), DSP.peak(b.right))), dcOffset: Double(max(abs(meanL), abs(meanR))),
            clipped: clipped, octaves: octaves, harshness: harsh.isFinite ? harsh : 0, harshnessHz: harshHz, maxJump: jump,
            tailDb: rmsDb(d - 0.25, 0.25), tailDecay: rmsDb(d - 2.25, 0.5) - rmsDb(d - 0.75, 0.5),
            correlation: ll > 0 && rr > 0 ? Double(dot / sqrt(ll * rr)) : 1)
    }

    var summary: String {
        let bands = zip(Self.bandCentres, octaves).map { c, v in "\(c >= 1000 ? "\(Int(c / 1000))k" : "\(Int(c))") \(Int(v.rounded()))" }
        return String(format: "%.2f s, %.1f LUFS, TP %.1f dBTP, peak %.1f dBFS, DC %.5f, clipped %d, corr %.2f, harsh +%.1f dB @%.0f Hz, max jump %.1f dB, tail %.0f dBFS (decays %.0f dB)\n  octaves: ",
                      duration, lufs, truePeak, samplePeak, dcOffset, clipped, correlation, harshness, harshnessHz, maxJump, tailDb, tailDecay)
            + bands.joined(separator: " · ")
    }
}
