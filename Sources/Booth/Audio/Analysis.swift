import Accelerate
import Foundation

/// Objective measurements of a take. Shown in the Polish tab and returned by the MCP `analyze_take` tool.
struct Analysis: Codable, Equatable {
    var duration: Double
    var sampleRate: Double
    var lufs: Double
    var peakDb: Double
    var rmsDb: Double
    var noiseFloorDb: Double
    var snrDb: Double
    var clippedSamples: Int
    /// Share of energy (percent) in <250 Hz, 250 Hz–2 kHz, 2–6 kHz, >6 kHz.
    var bandLow: Double
    var bandMid: Double
    var bandPresence: Double
    var bandAir: Double

    var jsonObject: [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self))) as? [String: Any] ?? [:]
    }

    /// Plain-language hints, useful for both the UI and an LLM deciding what to tweak.
    var notes: [String] {
        var n: [String] = []
        if clippedSamples > 0 { n.append("\(clippedSamples) clipped samples: record with lower input gain.") }
        if peakDb < -18 { n.append("Recording is quiet (peak \(Int(peakDb)) dBFS); loudness stage will add gain and noise.") }
        if noiseFloorDb > -55 { n.append("Noise floor is high (\(Int(noiseFloorDb)) dBFS): denoise or the DeepFilterNet enhancer will help.") }
        if bandLow > 45 { n.append("Bass-heavy (proximity effect?): raise HPF or cut 150–300 Hz.") }
        if bandPresence < 8 { n.append("Dull: a presence boost around 3–6 kHz will add clarity.") }
        if bandAir > 12 { n.append("Lots of top end: check sibilance / de-esser threshold.") }
        return n
    }

    static func of(_ buf: AudioBuffer) -> Analysis {
        let x = buf.samples, fs = buf.sampleRate
        let count = vDSP_Length(x.count)
        var peak: Float = 0, rms: Float = 0
        vDSP_maxmgv(x, 1, &peak, count)
        vDSP_rmsqv(x, 1, &rms, count)
        let clipped = x.reduce(0) { $0 + (abs($1) >= 0.999 ? 1 : 0) }

        // Noise floor: 10th percentile of 50 ms block RMS.
        let blk = max(1, Int(0.05 * fs))
        var levels: [Float] = []
        x.withUnsafeBufferPointer { p in
            var i = 0
            while i + blk <= p.count {
                var r: Float = 0
                vDSP_rmsqv(p.baseAddress! + i, 1, &r, vDSP_Length(blk))
                levels.append(r)
                i += blk
            }
        }
        levels.sort()
        let floor = levels.isEmpty ? 0 : levels[levels.count / 10]
        let speech = levels.isEmpty ? 0 : levels[levels.count * 9 / 10]

        // Band balance from a Welch-averaged spectrum.
        let n = 4096
        var bands = [Double](repeating: 0, count: 4)
        if x.count >= n {
            let fft = RealFFT(n: n)
            var win = [Float](repeating: 0, count: n)
            vDSP_hann_window(&win, vDSP_Length(n), Int32(vDSP_HANN_NORM))
            var frame = [Float](repeating: 0, count: n)
            var re = [Float](repeating: 0, count: n / 2), im = re
            var acc = [Double](repeating: 0, count: n / 2)
            let step = max(n / 2, (x.count - n) / 400) // cap at ~400 frames for speed
            var start = 0
            x.withUnsafeBufferPointer { p in
                while start + n <= p.count {
                    vDSP_vmul(p.baseAddress! + start, 1, win, 1, &frame, 1, vDSP_Length(n))
                    fft.forward(frame, &re, &im)
                    for k in 1..<(n / 2) { acc[k] += Double(re[k] * re[k] + im[k] * im[k]) }
                    start += step
                }
            }
            for k in 1..<(n / 2) {
                let f = Double(k) * fs / Double(n)
                let b = f < 250 ? 0 : f < 2000 ? 1 : f < 6000 ? 2 : 3
                bands[b] += acc[k]
            }
            let total = max(bands.reduce(0, +), 1e-20)
            bands = bands.map { $0 / total * 100 }
        }

        func r1(_ v: Double) -> Double { v.isFinite ? (v * 10).rounded() / 10 : -150 }
        return Analysis(
            duration: r1(buf.duration), sampleRate: fs,
            lufs: r1(Loudness.integrated(x, fs: fs)),
            peakDb: r1(DSP.gainToDb(peak)), rmsDb: r1(DSP.gainToDb(rms)),
            noiseFloorDb: r1(DSP.gainToDb(floor)),
            snrDb: r1(DSP.gainToDb(speech) - DSP.gainToDb(floor)),
            clippedSamples: clipped,
            bandLow: r1(bands[0]), bandMid: r1(bands[1]), bandPresence: r1(bands[2]), bandAir: r1(bands[3]))
    }
}
