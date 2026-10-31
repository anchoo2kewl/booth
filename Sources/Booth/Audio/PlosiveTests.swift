import Foundation

/// `Booth plosive-test <out-dir> [take.wav]`: on a synthetic voice with pops added, the pops drop and the voice
/// doesn't; on a real take, how many pops it finds and what it changes (files to listen to in out-dir).
enum PlosiveTests {
    static func run(_ a: [String]) {
        guard let dir = a.first else { print("usage: Booth plosive-test <out-dir> [take.wav]"); exit(2) }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failed = false
        func check(_ ok: Bool, _ s: String) { print((ok ? "PASS " : "FAIL ") + s); if !ok { failed = true } }
        let fs = 48000.0
        // a voiced vowel (120 Hz with harmonics shaped by two formants) for 3 s, pops at 0.5, 1.5 and 2.5 s
        var x = [Float](repeating: 0, count: Int(3 * fs))
        for i in x.indices {
            let t = Double(i) / fs
            var v = 0.0
            for h in 1...30 {
                let f = 120.0 * Double(h)
                let amp = 1 / Double(h) * (exp(-pow((f - 700) / 300, 2)) + 0.6 * exp(-pow((f - 1200) / 400, 2)) + 0.25)
                v += amp * sin(2 * .pi * f * t)
            }
            x[i] = Float(v * 0.12 * min(1, t / 0.08))   // eases in like speech does
        }
        let voice = x
        for p in [0.5, 1.5, 2.5] {
            for i in 0..<Int(0.05 * fs) {
                let t = Double(i) / fs
                x[Int(p * fs) + i] += Float(0.9 * exp(-t / 0.012) * sin(2 * .pi * 55 * t))
            }
        }
        func lowRMS(_ s: [Float], _ a: Double, _ b: Double) -> Double {
            var l = Array(s[Int(a * fs)..<Int(b * fs)])
            Biquad.lowPass(fs: fs, f: 120).process(&l)
            return 10 * log10(l.map { Double($0 * $0) }.reduce(0, +) / Double(l.count) + 1e-12)
        }
        var y = x
        let pops = Plosives.reduce(&y, fs: fs)
        let before = lowRMS(x, 1.5, 1.55), after = lowRMS(y, 1.5, 1.55)
        check(pops == 3, "finds the 3 pops (found \(pops))")
        check(before - after > 8, String(format: "pops' thump down %.1f dB", before - after))
        var v2 = voice
        _ = Plosives.reduce(&v2, fs: fs)
        let diff = zip(voice, v2).map { Double(abs($0 - $1)) }.max() ?? 0
        check(diff < 0.01, String(format: "plain voice untouched (max change %.4f)", diff))
        if a.count > 2, a[2] == "scan" {
            // where the low band jumps above the speech band (10 ms blocks): candidates to listen to
            do {
                let x = try AudioIO.resample(AudioIO.load(URL(fileURLWithPath: a[1])), to: fs).samples
                func band(_ lo: Double, _ hi: Double) -> [Double] {
                    var y = x
                    Biquad.highPass(fs: fs, f: lo).process(&y); Biquad.highPass(fs: fs, f: lo).process(&y)
                    Biquad.lowPass(fs: fs, f: hi).process(&y); Biquad.lowPass(fs: fs, f: hi).process(&y)
                    let h = Int(0.01 * fs)
                    return stride(from: 0, to: y.count - h, by: h).map { i in 10 * log10(y[i..<i + h].map { Double($0 * $0) }.reduce(0, +) / Double(h) + 1e-12) }
                }
                for (lo, hi) in [(40.0, 120.0), (60.0, 200.0)] {
                    let L = band(lo, hi), M = band(300, 3000)
                    let loud = M.sorted()[Int(Double(M.count) * 0.95)]
                    let med = (L.indices.filter { M[$0] > loud - 25 }.map { L[$0] - M[$0] }).sorted()
                    var c: [(Double, Double, Double)] = []
                    for i in 3..<L.count where L[i] - L[i - 3] > 8 && L[i] > loud - 20 && L[i] - M[i] > (med.isEmpty ? 0 : med[med.count / 2]) + 6 {
                        if let last = c.last, Double(i) * 0.01 - last.0 < 0.15 { if L[i] - M[i] > last.1 { c[c.count - 1] = (Double(i) * 0.01, L[i] - M[i], L[i] - loud) }; continue }
                        c.append((Double(i) * 0.01, L[i] - M[i], L[i] - loud))
                    }
                    print(String(format: "SCAN %.0f–%.0f Hz: typical low−speech %.1f dB; %d candidates", lo, hi, med.isEmpty ? 0 : med[med.count / 2], c.count))
                    for e in c.prefix(25) { print(String(format: "  %6.2f s  low−speech %+.1f dB  low vs loud speech %+.1f dB", e.0, e.1, e.2)) }
                }
            } catch { print("scan: \(error)") }
            exit(0)
        }
        if a.count > 1 {
            do {
                let take = try AudioIO.resample(AudioIO.load(URL(fileURLWithPath: a[1])), to: fs)
                var raw = take.samples
                DSP.highPass(&raw, fs: fs, hz: 80)   // as the chain has it by then
                var z = raw
                let n = Plosives.reduce(&z, fs: fs)
                try AudioIO.save(AudioBuffer(samples: raw, sampleRate: fs), to: out.appendingPathComponent("before.wav"), format: .pcm24)
                try AudioIO.save(AudioBuffer(samples: z, sampleRate: fs), to: out.appendingPathComponent("deplosived.wav"), format: .pcm24)
                let changed = zip(raw, z).filter { abs($0 - $1) > 0.002 }.count
                print(String(format: "INFO real take (%.0f s): %d pops reduced; %.2f%% of samples changed; listen: %@", Double(z.count) / fs, n,
                             100 * Double(changed) / Double(max(1, z.count)), out.appendingPathComponent("deplosived.wav").path))
            } catch { check(false, "take: \(error.localizedDescription)") }
        }
        print(failed ? "SOME FAILED" : "ALL PASS")
        exit(failed ? 1 : 0)
    }
}
