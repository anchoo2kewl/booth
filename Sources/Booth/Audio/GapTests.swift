import Foundation

/// `Booth gap-test <out-dir> [take.wav] [preset]`: a synthetic voice (pitched words with breaths and a gulp between)
/// keeps its words and loses the rest; on a real take, every transcribed word survives silencing the gaps, and the
/// loudest things removed are listed (with both versions written to listen to).
enum GapTests {
    static func run(_ a: [String]) {
        guard let dir = a.first else { print("usage: Booth gap-test <out-dir> [take.wav] [preset]"); exit(2) }
        // gap-test dump <processed.wav> <from> <to>: the detector's view, per 10 ms frame
        if dir == "dump", a.count >= 4, let b = try? AudioIO.load(URL(fileURLWithPath: a[1])), let t0 = Double(a[2]), let t1 = Double(a[3]) {
            let d = Gaps.debug(b.samples, fs: b.sampleRate)
            for i in Int(t0 * 100)..<min(d.count, Int(t1 * 100)) {
                let f = d[i]
                print(String(format: "%7.2f  lv %6.1f  br %.2f  ac %.2f  %@ %@", Double(i) / 100, f.level, f.bright, f.ac, f.voiced ? "V" : ".", f.keep ? "KEEP" : "-"))
            }
            exit(0)
        }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failed = false
        func check(_ ok: Bool, _ s: String) { print((ok ? "PASS " : "FAIL ") + s); if !ok { failed = true } }
        func rmsDb(_ x: ArraySlice<Float>) -> Double { DSP.gainToDb((x.map { $0 * $0 }.reduce(0, +) / Float(max(1, x.count))).squareRoot()) }
        let fs = 48000.0
        // synthetic: 0.4 s words (pitched, with an "s" tail), 0.5 s breaths (noise) and a gulp (a low thud) between
        var x = [Float](repeating: 0, count: Int(fs * 6))
        var words: [(Int, Int)] = [], junk: [(Int, Int)] = []
        for k in 0..<5 {
            let a = Int(Double(k) * 1.2 * fs), b = a + Int(0.4 * fs)
            for i in a..<b { let t = Double(i) / fs; x[i] = Float(0.3 * sin(2 * .pi * 140 * t) + 0.12 * sin(2 * .pi * 280 * t) + 0.06 * sin(2 * .pi * 420 * t)) }
            // "s": bright noise for 80 ms after the word
            var hs = (0..<Int(0.08 * fs)).map { _ in Float.random(in: -0.08...0.08) }
            Biquad.highPass(fs: fs, f: 4000, q: 0.7071).process(&hs)
            for (j, v) in hs.enumerated() where b + j < x.count { x[b + j] += v }
            words.append((a, b + hs.count))
            let c = b + Int(0.25 * fs), d = c + Int(0.4 * fs)
            if k % 2 == 0 {
                var br = (0..<(d - c)).map { _ in Float.random(in: -0.03...0.03) }
                Biquad.lowPass(fs: fs, f: 2000, q: 0.7071).process(&br)
                for (j, v) in br.enumerated() where c + j < x.count { x[c + j] += v * Float(sin(.pi * Double(j) / Double(br.count))) }
            } else {
                for j in 0..<Int(0.06 * fs) where c + j < x.count { x[c + j] += Float(0.15 * exp(-Double(j) / (0.01 * fs)) * sin(2 * .pi * 70 * Double(j) / fs)) }
            }
            junk.append((c, d))
        }
        let before = x
        Gaps.apply(&x, fs: fs, mask: Gaps.speechMask(before, fs: fs), amount: 1)
        let wordLoss = words.map { rmsDb(before[$0.0..<$0.1]) - rmsDb(x[$0.0..<$0.1]) }.max() ?? 99
        check(wordLoss < 0.5, String(format: "words (with their \"s\") are kept (at most %.2f dB lower)", wordLoss))
        let junkLeft = junk.map { rmsDb(x[$0.0 + Int(0.07 * fs)..<$0.1]) }.max() ?? 0
        check(junkLeft < -80, String(format: "breaths and the gulp are silent (loudest left %.0f dBFS)", junkLeft))
        var half = before
        Gaps.apply(&half, fs: fs, mask: Gaps.speechMask(before, fs: fs), amount: 0.5)
        let halfDrop = rmsDb(before[junk[0].0 + 4800..<junk[0].1]) - rmsDb(half[junk[0].0 + 4800..<junk[0].1])
        check(abs(halfDrop - 30) < 3, String(format: "50%% turns the gaps down about 30 dB (%.1f)", halfDrop))
        var none = before
        Gaps.apply(&none, fs: fs, mask: Gaps.speechMask(before, fs: fs), amount: 0)
        check(none == before, "0% leaves the audio untouched")

        if a.count > 1 {
            do {
                let take = try AudioIO.load(URL(fileURLWithPath: a[1]))
                let preset = Preset.all.first { $0.name == (a.count > 2 ? a[2] : "Podcast") }?.settings ?? ChainSettings()
                var off = preset; off.gapSilence = 0
                var on = preset; on.gapSilence = 1
                let plain = try Processor.run(take, settings: off), gapped = try Processor.run(take, settings: on)
                try AudioIO.save(plain, to: out.appendingPathComponent("gaps-off.wav"), format: .pcm24)
                try AudioIO.save(gapped, to: out.appendingPathComponent("gaps-on.wav"), format: .pcm24)
                let r = plain.sampleRate
                // 1. nothing at speaking level is turned down: runs of 50 ms or more within 15 dB of loud speech (a
                //    single loud frame on its own is a click or a gulp, which should go)
                let hop0 = Int(0.01 * r), nf = plain.samples.count / hop0
                let lv = (0..<nf).map { rmsDb(plain.samples[($0 * hop0)..<(($0 + 1) * hop0)]) }
                let loud = lv.sorted().percentile(0.95) ?? -20
                var hurt: [String] = []
                let speaking = (0..<nf).map { k in (max(0, k - 2)...min(nf - 1, k + 2)).allSatisfy { lv[$0] > loud - 15 } }
                for k in 0..<nf where speaking[k] {
                    let d = lv[k] - rmsDb(gapped.samples[(k * hop0)..<((k + 1) * hop0)])
                    if d > 3 { hurt.append(String(format: "%.2f s (−%.0f dB)", Double(k) / 100, d)) }
                }
                check(hurt.isEmpty, "nothing at speaking level is turned down" + (hurt.isEmpty ? "" : " (\(hurt.count) frames: " + hurt.prefix(10).joined(separator: ", ") + ")"))
                // 2. whisper hears the same words with the gaps silenced
                func text(_ b: AudioBuffer) throws -> [(w: String, t: Double)] {
                    try Transcriber.words(b).map { ($0.w.lowercased().filter { $0.isLetter || $0.isNumber }, $0.s) }.filter { !$0.w.isEmpty }
                }
                let wa = try text(plain), wb = try text(gapped)
                let ta = wa.map(\.w), tb = wb.map(\.w)
                // longest common subsequence: what's in one and not the other
                var L = [[Int]](repeating: [Int](repeating: 0, count: tb.count + 1), count: ta.count + 1)
                for x in stride(from: ta.count - 1, through: 0, by: -1) { for y in stride(from: tb.count - 1, through: 0, by: -1) {
                    L[x][y] = ta[x] == tb[y] ? L[x + 1][y + 1] + 1 : max(L[x + 1][y], L[x][y + 1]) } }
                var x0 = 0, y0 = 0, lost: [String] = [], added: [String] = []
                while x0 < ta.count && y0 < tb.count {
                    if ta[x0] == tb[y0] { x0 += 1; y0 += 1 } else if L[x0 + 1][y0] >= L[x0][y0 + 1] { lost.append(String(format: "%@@%.1f", ta[x0], wa[x0].t)); x0 += 1 } else { added.append(String(format: "%@@%.1f", tb[y0], wb[y0].t)); y0 += 1 }
                }
                lost += ta[x0...]; added += tb[y0...]
                // spelling differences aren't lost words: "run time"/"runtime", "read me"/"readme"
                func word(_ x: String) -> String { String(x.prefix { $0 != "@" }) }
                for (p, q) in [(lost, added), (added, lost)] {
                    for k in 0..<max(0, p.count - 1) {
                        let joined = word(p[k]) + word(p[k + 1])
                        if let m = q.firstIndex(where: { word($0) == joined }) {
                            let drop = Set([p[k], p[k + 1], q[m]])
                            lost.removeAll { drop.contains($0) }; added.removeAll { drop.contains($0) }
                        }
                    }
                }
                // whisper doesn't hear the same audio twice the same way, so a word it heard differently only counts as
                // lost if something within 30 dB of loud speech was turned down within half a
                // second of it
                func touched(_ t: Double) -> Bool {
                    let a0 = max(0, Int((t - 0.5) * 100)), b0 = min(nf, Int((t + 0.5) * 100))
                    return (a0..<max(a0, b0)).contains { k in lv[k] > loud - 30 && lv[k] - rmsDb(gapped.samples[(k * hop0)..<((k + 1) * hop0)]) > 3 }
                }
                let real = lost.filter { w in Double(w.split(separator: "@").last ?? "").map(touched) ?? true }
                if !lost.isEmpty { print("INFO whisper heard differently (audio unchanged near them unless listed as lost): \(lost.joined(separator: " ")) → \(added.joined(separator: " "))") }
                check(real.isEmpty, "no word is lost with the gaps silenced (\(ta.count) words" + (real.isEmpty ? ")" : "; lost: " + real.joined(separator: " ") + ")"))
                // what was removed: runs where the gapped version is silent, loudest first
                let hop = Int(0.01 * r)
                var runs: [(t: Double, len: Double, db: Double)] = []
                var i = 0
                let n = plain.samples.count / hop
                while i < n {
                    let sil = gapped.samples[(i * hop)..<((i + 1) * hop)].allSatisfy { $0 == 0 }
                    if !sil { i += 1; continue }
                    var j = i
                    while j < n && gapped.samples[(j * hop)..<((j + 1) * hop)].allSatisfy({ $0 == 0 }) { j += 1 }
                    runs.append((Double(i) / 100, Double(j - i) / 100, rmsDb(plain.samples[(i * hop)..<(j * hop)])))
                    i = j
                }
                let total = runs.map(\.len).reduce(0, +)
                print(String(format: "INFO %d gaps silenced, %.1f s in all; loudest removed:", runs.count, total))
                for g in runs.sorted(by: { $0.db > $1.db }).prefix(10) { print(String(format: "     %6.2f s  %.2f s long  %.0f dBFS", g.t, g.len, g.db)) }
            } catch {
                check(false, "real take: \(error.localizedDescription)")
            }
        }
        print(failed ? "SOME FAILED" : "ALL PASS")
        exit(failed ? 1 : 0)
    }
}
