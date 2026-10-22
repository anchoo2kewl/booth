import Accelerate
import Foundation

/// ITU-R BS.1770-4 integrated loudness (mono). Returns LUFS, or -inf for silence.
enum Loudness {
    static func integrated(_ x: [Float], fs: Double) -> Double {
        let block = Int(0.4 * fs), hop = Int(0.1 * fs)
        guard x.count >= block else { return -.infinity }

        // K-weighting: pre-filter shelf + RLB high-pass.
        var y = x
        Biquad.highShelf(fs: fs, f: 1681.9744509555319, gainDb: 3.99984385397, q: 0.7071752369554193).process(&y)
        Biquad.highPass(fs: fs, f: 38.13547087613982, q: 0.5003270373253953).process(&y)

        var z: [Double] = []
        z.reserveCapacity(x.count / hop)
        y.withUnsafeBufferPointer { p in
            var start = 0
            while start + block <= p.count {
                var ms: Float = 0
                vDSP_measqv(p.baseAddress! + start, 1, &ms, vDSP_Length(block))
                z.append(Double(ms))
                start += hop
            }
        }
        func lufs(_ v: Double) -> Double { -0.691 + 10 * log10(max(v, 1e-20)) }

        let abs = z.filter { lufs($0) > -70 }
        guard !abs.isEmpty else { return -.infinity }
        let rel = lufs(abs.reduce(0, +) / Double(abs.count)) - 10
        let gated = abs.filter { lufs($0) > rel }
        guard !gated.isEmpty else { return -.infinity }
        return lufs(gated.reduce(0, +) / Double(gated.count))
    }
}
